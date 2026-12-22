#!/usr/bin/env bash
# Recover an Elysium testnet node that computed wrong blocks when EL1Read was
# scheduled (block 36560780) or activated (block 36723025). See RECOVERY.md.
#
#   recover.sh check   [--rpc URL] [--container NAME | --unit UNIT]
#   recover.sh docker  CONTAINER [options]
#   recover.sh systemd UNIT      [options]
#   recover.sh verify  [--rpc URL] [--ref-rpc URL] [--timeout SECONDS]
#
# docker and systemd only print what they would do unless --apply is given.
set -euo pipefail

IMAGE_DEFAULT=ghcr.io/kinetiq-research/elysium-rpc@sha256:aa3c33ae808cebaaccba7a9c344c7076b17250363e0465f5a1a4cc1db9a8749a
OPERATOR_VERSION=v0.2.1+4ed322b9
REF_RPC_DEFAULT=https://rpc-elysium-testnet.t.conduit.xyz
CHAIN_ID=99801
SCHEDULE_BLOCK=36560780
SCHEDULE_HASH=0x12f3a6216998b913dd9356bff7b760150d17b18732ba57c0bd8e92443c9447a0
CHECK1_BLOCK=36560790
CHECK1_HASH=0x3cc47cdd6677806e013e455ab725c027323ce19cbb130d4466b4d94677d505c2
ACTIVATION_BLOCK=36723025
ACTIVATION_HASH=0x0cddd8b2d612b5a4422fac1bd3aee47775ad078a7372424fc954a36001d0e79f
RECOVERY_FLAGS=(--node.transaction-streamer.shutdown-on-blockhash-mismatch=false --init.then-quit)

RPC=http://127.0.0.1:8547
REF_RPC=$REF_RPC_DEFAULT
IMAGE=$IMAGE_DEFAULT
BATCH=""
APPLY=0
BACKUP_DONE=0
ZFS_DATASET=""
WAIT=1
VERIFY_TIMEOUT=14400
REWIND_TIMEOUT=7200
STOP_TIMEOUT=300
IGNORE_ENTRYPOINT=0
CONTAINER=""
UNIT=""
WORK=""

log()  { printf '%s\n' "$*" >&2; }
step() { printf '\n==> %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

usage() {
  sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'
  cat <<'EOF'

Options:
  --rpc URL             the node's JSON-RPC (default http://127.0.0.1:8547)
  --ref-rpc URL         a trusted testnet RPC to compare with (default the public one)
  --image IMAGE         docker: override the pinned v0.2.1 image
  --batch N             rewind to batch N instead of the one diagnosed (8624 or 8720)
  --apply               make the changes; without it, only print the plan
  --backup-done         confirm the node's data is backed up (required with --apply)
  --zfs-snapshot DS     instead, snapshot ZFS dataset DS before the rewind
  --no-wait             start the node, but don't wait to verify it
  --ignore-entrypoint   docker: go on although the old container has a custom entrypoint
  --stop-timeout S      seconds to wait for the node to stop (default 300)
  --rewind-timeout S    seconds to allow the rewind run (default 7200)
  --timeout S           verify: seconds to wait for catch-up and advancing heads (default 14400)
EOF
}

need() { command -v "$1" >/dev/null || die "$1 is required"; }

# Operators may share the plan. Keep values (including credentials in URLs) out of it.
report_flags() {
  local arg
  local -a names=()
  for arg in "$@"; do
    if [[ "$arg" =~ ^--[[:alnum:]_.-]+(=|$) ]]; then names+=("${arg%%=*}"); fi
  done
  log "Flags (values hidden): ${names[*]}"
}

known_build() { [[ "$1" == "$OPERATOR_VERSION"* ]]; }

# --- JSON-RPC -----------------------------------------------------------------

rpc() { # url method params -> raw response ("" on failure)
  curl -q -fs -m 10 "$1" -H 'content-type: application/json' \
    -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$2\",\"params\":$3}" 2>/dev/null || true
}
rpc_number() {
  local r
  r=$(rpc "$1" "$2" '[]' | jq -r '.result // empty' 2>/dev/null) || return 1
  [[ "$r" =~ ^0x[[:xdigit:]]+$ ]] && printf '%d\n' "$r"
}
block_number() { rpc_number "$1" eth_blockNumber; }
chain_id() { rpc_number "$1" eth_chainId; }
block_hash() {
  rpc "$1" eth_getBlockByNumber "[\"$(printf '0x%x' "$2")\",false]" |
    jq -r '.result.hash | strings | select(test("^0x[0-9a-fA-F]{64}$")) | ascii_downcase' 2>/dev/null || true
}

batch_reorg_block() { # the last block kept by --init.reorg-to-batch, for the known batches
  case "$1" in 8624) echo 36560678 ;; 8720) echo 36722329 ;; *) echo "" ;; esac
}
with_commas() { printf '%s' "$1" | rev | sed 's/\([0-9]\{3\}\)/\1,/g; s/,$//' | rev; }

# --- Diagnosis ----------------------------------------------------------------
# Sets DIAG to one of: unaffected, 8624, 8720, unknown; DIAG_WHY says why.

diagnose_rpc() {
  local head h1 ha cid
  head=$(block_number "$RPC") || true
  [ -n "${head:-}" ] || return 1
  cid=$(chain_id "$RPC") || true
  [ -n "${cid:-}" ] || return 1 # it stopped answering (a node in a restart loop): use its log
  [ "$cid" = "$CHAIN_ID" ] || die "the node is on chain $cid, expected Elysium testnet ($CHAIN_ID)"
  if [ "$head" -lt "$SCHEDULE_BLOCK" ]; then
    DIAG=unaffected; DIAG_WHY="head $head is below block $SCHEDULE_BLOCK"; return 0
  fi
  local first=$CHECK1_BLOCK expected=$CHECK1_HASH
  if [ "$head" -lt "$CHECK1_BLOCK" ]; then
    first=$SCHEDULE_BLOCK; expected=$SCHEDULE_HASH
  fi
  h1=$(block_hash "$RPC" "$first")
  [ -n "$h1" ] || return 1
  if [ "$h1" != "$expected" ]; then
    DIAG=8624; DIAG_WHY="block $first has hash $h1, the chain has $expected"; return 0
  fi
  if [ "$head" -ge "$ACTIVATION_BLOCK" ]; then
    ha=$(block_hash "$RPC" "$ACTIVATION_BLOCK")
    [ -n "$ha" ] || return 1
    if [ "$ha" != "$ACTIVATION_HASH" ]; then
      DIAG=8720; DIAG_WHY="block $ACTIVATION_BLOCK has hash ${ha:-none}, the chain has $ACTIVATION_HASH"; return 0
    fi
    DIAG=unaffected; DIAG_WHY="blocks $CHECK1_BLOCK and $ACTIVATION_BLOCK match the chain (head $head)"; return 0
  fi
  DIAG=unaffected
  DIAG_WHY="block $first matches the chain and head $head is below the activation block $ACTIVATION_BLOCK: upgrading is enough"
}

diagnose_logs() { # reads node logs on stdin
  local idx
  idx=$(grep -o "doesn't match locally computed hash.*msgIdx[=:] *[0-9]*" | grep -o 'msgIdx[=:] *[0-9]*' | grep -o '[0-9]*$' | sort -n | head -n1 || true)
  [ -n "$idx" ] || return 1
  DIAG=8624
  DIAG_WHY="block hash mismatch at msgIdx $idx. The log alone cannot rule out an earlier divergence"
}

node_logs() {
  if [ -n "$CONTAINER" ]; then docker logs --tail 200000 "$CONTAINER" 2>&1 || true
  elif [ -n "$UNIT" ]; then journalctl -u "$UNIT" --no-pager -o cat --since -14d 2>/dev/null || true
  fi
}

diagnose_from_logs() { # not in a pipeline: diagnose_logs must set DIAG in this shell
  local f; f=$(mktemp "${TMPDIR:-/tmp}/elysium-recover-log.XXXXXX")
  node_logs >"$f"
  diagnose_logs <"$f" || true
  rm -f "$f"
}

diagnose() {
  DIAG=unknown; DIAG_WHY="the node's RPC doesn't answer and its log has no block hash mismatch"
  if diagnose_rpc; then return 0; fi
  log "Incomplete RPC response. Reading the node's log instead."
  diagnose_from_logs
}

report_diagnosis() {
  step "Diagnosis"
  case "$DIAG" in
    unaffected) log "Not affected: $DIAG_WHY." ;;
    8624|8720)  log "Affected: $DIAG_WHY. Rewind to batch $DIAG." ;;
    *)          log "Unknown: $DIAG_WHY. Confirm the chain and database before overriding the batch. See RECOVERY.md." ;;
  esac
}

choose_batch() {
  if [ -n "$BATCH" ]; then
    [ "$BATCH" -gt 0 ] 2>/dev/null || die "--batch must be a positive number"
    log "Using --batch $BATCH (diagnosis: $DIAG)."
  elif [ "$DIAG" = 8624 ] || [ "$DIAG" = 8720 ]; then
    BATCH=$DIAG
  elif [ "$DIAG" = unaffected ]; then
    BATCH=none
  else
    die "can't tell which batch to rewind to. See RECOVERY.md before using --batch."
  fi
}

# --- Rewind result ------------------------------------------------------------

check_rewind_log() { # logfile exitcode
  local f=$1 rc=$2 want
  if grep -q 'attempted to reorg to future batch count' "$f"; then
    local n; n=$(grep -o 'sequencerBatchCount=[0-9]*' "$f" | tail -n1 | grep -o '[0-9]*$' || true)
    die "the node never read batch $BATCH. Run again with --batch <N-1>, N being its last sequencerBatchCount${n:+ (here $n, so --batch $((n-1)))}. Log: $f"
  fi
  grep -q 'reorg target block not found' "$f" && die "the rewind found no block to rewind to: nothing was rewound. Restore your backup and ask the network team for a snapshot. Log: $f"
  grep -q 'missing parent' "$f" && die "the node has no saved state old enough to rewind to (missing parent). Restore your backup and ask the network team for a snapshot. Log: $f"
  [ "$rc" = 0 ] || die "the rewind exited with code $rc. Log: $f"
  want=$(batch_reorg_block "$BATCH")
  if [ -n "$want" ]; then
    grep -q "Large chain reorg detected.*number=$(with_commas "$want")" "$f" \
      || die "exit code 0, but the log has no 'Large chain reorg detected number=$(with_commas "$want")': check $f before starting the node"
  else
    grep -q 'Large chain reorg detected' "$f" || die "exit code 0, but the log has no 'Large chain reorg detected': check $f"
  fi
  log "Rewind succeeded: exit code 0, $(grep -o 'Large chain reorg detected.*number=[0-9,]*' "$f" | head -n1 | tr -s ' ')."
}

# --- Verify -------------------------------------------------------------------

# A historical match alone cannot establish that the node is serving current data.
verify_recent() {
  local recent=$1 rh lh
  rh=$(block_hash "$REF_RPC" "$recent")
  [ -n "$rh" ] || die "reference block $recent unavailable. Retry with a healthy --ref-rpc."
  lh=$(block_hash "$RPC" "$recent")
  [ -n "$lh" ] || die "local block $recent unavailable"
  [ "$rh" = "$lh" ] || die "block $recent has hash $lh, the reference RPC has $rh"
  log "Block $recent matches the reference RPC."
}

verify() {
  step "Verifying the node"
  local deadline=$((SECONDS + VERIFY_TIMEOUT)) start=$SECONDS v head ref gap common
  local last=-1 progress=$SECONDS checked=0 prev_head=-1 prev_ref=-1
  local max_gap=5 depth=5
  [ "${RPC%/}" != "${REF_RPC%/}" ] || die "use an independent --ref-rpc"
  while :; do
    v=$(rpc "$RPC" web3_clientVersion '[]' | jq -r '.result // empty' 2>/dev/null || true)
    [ -n "$v" ] && break
    [ $((SECONDS - start)) -lt 600 ] || die "the node didn't answer within 10 minutes"
    verify_wait "$deadline"
  done
  known_build "${v#nitro/}" || die "expected $OPERATOR_VERSION"
  [ "$(chain_id "$RPC")" = "$CHAIN_ID" ] || die "couldn't confirm Elysium testnet ($CHAIN_ID)"
  log "Version: $v"
  while :; do
    head=$(block_number "$RPC") || die "couldn't read the local head"
    if [ "$head" -gt "$last" ]; then progress=$SECONDS; last=$head; fi
    [ $((SECONDS - progress)) -lt 600 ] || die "the head has been stuck at $head for 10 minutes"
    if (( head <= ACTIVATION_BLOCK )); then
      log "Catching up: local head $head, activation block $ACTIVATION_BLOCK."
      checked=0; prev_head=-1; prev_ref=-1
      verify_wait "$deadline"
      continue
    fi
    if [ "$checked" = 0 ]; then
      [ "$(block_hash "$RPC" "$CHECK1_BLOCK")" = "$CHECK1_HASH" ] || die "block $CHECK1_BLOCK missing or incorrect"
      [ "$(block_hash "$RPC" "$ACTIVATION_BLOCK")" = "$ACTIVATION_HASH" ] || die "block $ACTIVATION_BLOCK missing or incorrect"
      log "Blocks $CHECK1_BLOCK and $ACTIVATION_BLOCK match the chain."
      [ "$(chain_id "$REF_RPC")" = "$CHAIN_ID" ] || die "couldn't confirm reference chain $CHAIN_ID. Check --ref-rpc."
      checked=1
    fi
    ref=$(block_number "$REF_RPC") || die "couldn't read the reference head. Check --ref-rpc."
    gap=$((ref - head))
    log "Local head $head, reference head $ref."
    if (( gap < -max_gap || gap > max_gap )); then
      prev_head=-1; prev_ref=-1
    elif (( prev_head >= 0 && head > prev_head && ref > prev_ref )); then
      common=$((head < ref ? head : ref))
      verify_recent "$((common - depth))"
      log "Verified: both heads advanced within $max_gap blocks of each other."
      return 0
    else
      prev_head=$head; prev_ref=$ref
    fi
    verify_wait "$deadline"
  done
}

verify_wait() {
  local remaining=$(($1 - SECONDS))
  (( remaining > 0 )) || die "verification timed out. Keep the node out of service and retry verify."
  sleep "$((remaining < 10 ? remaining : 10))"
}

# --- Docker -------------------------------------------------------------------

dinspect() { docker inspect -f "$1" "$CONTAINER"; }

docker_mode() {
  need docker; need curl
  need timeout
  docker inspect "$CONTAINER" >/dev/null 2>&1 || die "no container named $CONTAINER"
  WORK=$(mktemp -d "${TMPDIR:-/tmp}/elysium-recover.XXXXXX")

  local old_image running compose_project compose_service compose_dir
  old_image=$(dinspect '{{.Config.Image}}')
  running=$(dinspect '{{.State.Running}}')
  compose_project=$(dinspect '{{index .Config.Labels "com.docker.compose.project"}}' 2>/dev/null || true)
  compose_service=$(dinspect '{{index .Config.Labels "com.docker.compose.service"}}' 2>/dev/null || true)
  compose_dir=$(dinspect '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' 2>/dev/null || true)
  [ "$compose_project" = "<no value>" ] && compose_project=""
  local orig_restart; orig_restart=$(dinspect '{{.HostConfig.RestartPolicy.Name}}')
  if [ "$orig_restart" = on-failure ]; then
    local retries; retries=$(dinspect '{{.HostConfig.RestartPolicy.MaximumRetryCount}}')
    [ "$retries" = 0 ] || orig_restart="on-failure:$retries"
  fi
  [ "$(dinspect '{{.HostConfig.AutoRemove}}')" = false ] || die "stopping this --rm container removes it. Back up the data and recover by hand."
  [ "$(dinspect '{{len .Mounts}}')" -gt 0 ] || die "no mounted storage to share with the rewind. Back up the database and recover by hand."

  # --volumes-from doesn't preserve connectivity to the parent or HyperEVM RPC.
  local net hosts host
  local -a network=()
  net=$(dinspect '{{.HostConfig.NetworkMode}}')
  [[ "$net" != container:* && "$(dinspect '{{len .NetworkSettings.Networks}}')" -le 1 ]] ||
    die "shared or multiple networks require manual recovery (see RECOVERY.md)"
  [ "$net" = default ] || network+=(--network "$net")
  hosts=$(dinspect '{{range .HostConfig.ExtraHosts}}{{println .}}{{end}}')
  while IFS= read -r host; do
    [ -z "$host" ] || network+=(--add-host "$host")
  done <<<"$hosts"

  # Environment the container sets beyond its image's defaults.
  local -a env_args=() env_names=()
  local e defaults config
  defaults=$(docker image inspect -f '{{json .Config.Env}}' "$(dinspect '{{.Image}}')")
  config=$(dinspect '{{json .Config}}')
  while IFS= read -r -d '' e; do
    case "${e%%=*}" in PATH|HOME|HOSTNAME) continue ;; esac
    env_args+=(-e "$e")
    env_names+=("${e%%=*}")
  done < <(jq -sj '((.[1].Env // []) - (.[0] // []))[] | ., "\u0000"' <<<"$defaults $config")

  step "Image"
  if [ "$APPLY" = 1 ] || ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
    docker pull --platform linux/amd64 "$IMAGE" >&2 || die "couldn't pull $IMAGE"
  fi
  local version digest
  version=$(docker run --rm --platform linux/amd64 "$IMAGE" --version 2>/dev/null | tail -n1)
  known_build "$version" || die "$IMAGE reports version '$version'. Expected $OPERATOR_VERSION"
  digest=$(docker image inspect -f '{{index .RepoDigests 0}}' "$IMAGE" 2>/dev/null || echo "$IMAGE")
  log "$IMAGE: $version ($digest)"

  # The node's arguments: the container's command, plus any flags its entrypoint passes after nitro.
  local -a entry=() cmd=() pre=() args=()
  mapfile -d '' -t entry < <(jq -j '.Entrypoint[]? | ., "\u0000"' <<<"$config")
  mapfile -d '' -t cmd < <(jq -j '.Cmd[]? | ., "\u0000"' <<<"$config")
  if [ ${#entry[@]} -gt 0 ]; then
    if [ "$(basename "${entry[0]}")" = nitro ]; then
      pre+=("${entry[@]:1}")
    elif [ "$IGNORE_ENTRYPOINT" = 1 ]; then
      log "Ignoring the container's custom entrypoint."
    else
      die "$CONTAINER has a custom entrypoint. Add any flags it sets to the container's command, or pass --ignore-entrypoint if it adds none."
    fi
  fi
  args=("${pre[@]}" "${cmd[@]}")

  step "Node"
  log "Container $CONTAINER (image $old_image, $([ "$running" = true ] && echo running || echo stopped))"
  [ ${#env_names[@]} -gt 0 ] && log "Environment names: ${env_names[*]}"
  log "Using network $net and the container's extra hosts. The image sets the user. Custom ulimits and resource limits are not copied."
  [ -n "$compose_project" ] && log "Docker Compose: project $compose_project, service $compose_service, in $compose_dir"
  report_flags "${args[@]}"

  if [ "$running" = true ]; then diagnose; else
    DIAG=unknown; DIAG_WHY="the container is stopped and its log has no block hash mismatch"
    diagnose_from_logs
  fi
  report_diagnosis
  choose_batch

  # The image runs as UID 1000: every mount the node writes must be writable by it.
  local unwritable
  unwritable=$(docker run --rm --platform linux/amd64 --volumes-from "$CONTAINER" --entrypoint sh "$IMAGE" -c \
    'for d in $(awk "\$2 ~ /^\/home\/user/ {print \$2}" /proc/mounts); do [ -w "$d" ] || echo "$d"; done') || die "couldn't check the mounted data"
  [ -z "$unwritable" ] || die "not writable by the image's user (UID 1000): $unwritable. Fix the ownership (chown -R 1000:1000 on the host directory) first."

  step "Plan"
  log "1. Disable restart and stop $CONTAINER (up to ${STOP_TIMEOUT}s)."
  if [ -n "$ZFS_DATASET" ]; then log "2. Snapshot ZFS dataset $ZFS_DATASET."; else log "2. Back up: you confirm with --backup-done."; fi
  if [ "$BATCH" = none ]; then log "3. No rewind needed."
  else log "3. Rewind to batch $BATCH: run $IMAGE once with the arguments above plus ${RECOVERY_FLAGS[*]} --init.reorg-to-batch=$BATCH."; fi
  if [ -n "$compose_project" ]; then
    log "4. You set the service's image to $IMAGE in $compose_dir and run: docker compose up -d --force-recreate $compose_service"
  else
    log "4. Rename $CONTAINER to $CONTAINER-pre-recovery, or with a timestamp if that name is taken (kept, stopped, for rollback), and start a new $CONTAINER on $IMAGE with the same arguments, volumes, ports, network, environment and restart policy."
  fi
  log "5. Verify checkpoints, catch-up and a recent common block."

  if [ "$APPLY" = 0 ]; then log; log "Nothing changed. Run again with --apply --backup-done (or --zfs-snapshot DATASET) to do it."; return 0; fi
  [ "$BACKUP_DONE" = 1 ] || [ -n "$ZFS_DATASET" ] || die "--apply needs --backup-done or --zfs-snapshot DATASET"

  step "Stopping $CONTAINER"
  docker update --restart=no "$CONTAINER" >/dev/null
  log "If recovery fails the old container stays stopped with restart disabled. After restoring the backup, restore its policy with docker update --restart=$orig_restart $CONTAINER."
  docker stop -t "$STOP_TIMEOUT" "$CONTAINER" >/dev/null
  take_zfs_snapshot

  if [ "$BATCH" != none ]; then
    step "Rewinding to batch $BATCH"
    local name rc logf="$WORK/rewind.log"
    name=$(docker run -d --platform linux/amd64 --volumes-from "$CONTAINER" "${network[@]}" "${env_args[@]}" "$IMAGE" \
      "${args[@]}" "${RECOVERY_FLAGS[@]}" --init.reorg-to-batch="$BATCH")
    rc=$(timeout "$REWIND_TIMEOUT" docker wait "$name" || echo timeout)
    docker logs "$name" >"$logf" 2>&1 || true
    if [ "$rc" = timeout ]; then
      docker stop -t 60 "$name" >/dev/null 2>&1 || true; docker rm -f "$name" >/dev/null 2>&1 || true
      die "the rewind didn't finish within ${REWIND_TIMEOUT}s. Restore your backup (the run may have stored blocks) and try again. Log: $logf"
    fi
    docker rm "$name" >/dev/null
    log "Log: $logf"
    check_rewind_log "$logf" "$rc"
  fi

  if [ -n "$compose_project" ]; then
    step "Next: start the node with Docker Compose"
    log "In $compose_dir, set the image of service '$compose_service' to $IMAGE"
    log "then run:  docker compose up -d --force-recreate $compose_service"
    log "and check: $0 verify --rpc <node-url>"
    return 0
  fi

  step "Starting $CONTAINER on $IMAGE"
  local old="$CONTAINER-pre-recovery"
  docker inspect "$old" >/dev/null 2>&1 && old="$CONTAINER-pre-recovery-$(date -u +%Y%m%dT%H%M%SZ)"
  local -a run=(docker run -d --platform linux/amd64 --name "$CONTAINER" --volumes-from "$old" "${network[@]}")
  while read -r p; do [ -n "$p" ] && run+=(-p "$p"); done < <(docker inspect -f \
    '{{range $c, $b := .HostConfig.PortBindings}}{{range $b}}{{if .HostIp}}{{.HostIp}}:{{end}}{{.HostPort}}:{{$c}}{{println}}{{end}}{{end}}' "$CONTAINER")
  [ -n "$orig_restart" ] && run+=(--restart "$orig_restart")
  local ld; ld=$(dinspect '{{.HostConfig.LogConfig.Type}}')
  run+=(--log-driver "$ld")
  while read -r o; do [ -n "$o" ] && run+=(--log-opt "$o"); done < <(docker inspect -f '{{range $k, $v := .HostConfig.LogConfig.Config}}{{$k}}={{$v}}{{println}}{{end}}' "$CONTAINER")
  docker rename "$CONTAINER" "$old"
  "${run[@]}" "${env_args[@]}" "$IMAGE" "${args[@]}" >/dev/null
  log "Started. The old container is kept as $old: remove it with 'docker rm $old' once the node is verified."
  if [ "$WAIT" = 1 ]; then verify; else log "Check it later with: $0 verify --rpc <node-url>"; fi
}

# --- systemd ------------------------------------------------------------------

unit_prop() { systemctl show "$UNIT" -p "$1" --value; }
service_prop() {
  busctl --json=short get-property org.freedesktop.systemd1 "$unit_path" org.freedesktop.systemd1.Service "$1"
}

systemd_mode() {
  need systemctl; need systemd-run; need busctl; need curl
  [ "$(id -u)" = 0 ] || die "systemd mode needs root: run it with sudo"
  [ "$(unit_prop LoadState)" = loaded ] || die "no systemd unit named $UNIT"
  WORK=$(mktemp -d "${TMPDIR:-/tmp}/elysium-recover.XXXXXX")

  # The text form of systemctl show loses argument boundaries. Read the loaded
  # service over D-Bus, including any drop-ins, before stopping the node.
  local unit_path exec bin user group wd active env files
  unit_path=$(busctl --json=short call org.freedesktop.systemd1 /org/freedesktop/systemd1 \
    org.freedesktop.systemd1.Manager LoadUnit s "$(unit_prop Id)" | jq -er '.data[0]')
  exec=$(service_prop ExecStart)
  jq -e '(.data | length) == 1 and .data[0][0] == .data[0][1][0]' <<<"$exec" >/dev/null ||
    die "expected a single direct ExecStart for $UNIT. Recover by hand (see RECOVERY.md)."
  local -a words=() args=()
  mapfile -d '' -t words < <(jq -j '.data[0][1][] | ., "\u0000"' <<<"$exec")
  bin=${words[0]}
  env=$(service_prop Environment)
  files=$(service_prop EnvironmentFiles)
  jq -e '.data | type == "array"' <<<"$env" >/dev/null || die "couldn't read Environment"
  jq -e '.data | type == "array"' <<<"$files" >/dev/null || die "couldn't read EnvironmentFiles"
  local version
  version=$("$bin" --version 2>/dev/null | tail -n1 || true)
  known_build "$version" || die "$bin reports '${version:-nothing}'. Expected $OPERATOR_VERSION. Install the release first (see Get the release in RECOVERY.md), point the unit at its bin/nitro, then run this again."
  args=("${words[@]:1}")
  user=$(unit_prop User); group=$(unit_prop Group); wd=$(unit_prop WorkingDirectory)
  active=$(systemctl is-active "$UNIT" || true)

  step "Node"
  log "Unit $UNIT ($active), runs $bin${user:+ as $user}"
  report_flags "${args[@]}"

  log "$bin: $version"

  if [ "$active" = active ]; then diagnose; else
    DIAG=unknown; DIAG_WHY="the unit isn't running and its journal has no block hash mismatch"
    diagnose_from_logs
  fi
  report_diagnosis
  choose_batch

  step "Plan"
  log "1. Stop $UNIT (up to ${STOP_TIMEOUT}s)."
  if [ -n "$ZFS_DATASET" ]; then log "2. Snapshot ZFS dataset $ZFS_DATASET."; else log "2. Back up: you confirm with --backup-done."; fi
  if [ "$BATCH" = none ]; then log "3. No rewind needed."
  else log "3. Rewind to batch $BATCH: run $bin once${user:+ as $user}, as a transient unit with $UNIT's environment, with its arguments plus ${RECOVERY_FLAGS[*]} --init.reorg-to-batch=$BATCH."; fi
  log "4. Start $UNIT."
  log "5. Verify checkpoints, catch-up and a recent common block."

  if [ "$APPLY" = 0 ]; then log; log "Nothing changed. Run again with --apply --backup-done (or --zfs-snapshot DATASET) to do it."; return 0; fi
  [ "$BACKUP_DONE" = 1 ] || [ -n "$ZFS_DATASET" ] || die "--apply needs --backup-done or --zfs-snapshot DATASET"

  step "Stopping $UNIT"
  systemctl stop "$UNIT" &
  local stopper=$!
  local t=0; while kill -0 "$stopper" 2>/dev/null && [ $t -lt "$STOP_TIMEOUT" ]; do sleep 1; t=$((t+1)); done
  kill -0 "$stopper" 2>/dev/null && { systemctl kill -s KILL "$UNIT"; wait "$stopper" || true; }
  case "$(systemctl is-active "$UNIT" || true)" in
    inactive|failed) ;;
    *) die "couldn't confirm that $UNIT stopped" ;;
  esac
  take_zfs_snapshot

  if [ "$BATCH" != none ]; then
    step "Rewinding to batch $BATCH"
    local name="${UNIT%.service}-recover-rewind" logf="$WORK/rewind.log" rc=0
    local -a props=(-p "RuntimeMaxSec=$REWIND_TIMEOUT")
    [ -n "$user" ] && props+=(-p "User=$user")
    [ -n "$group" ] && props+=(-p "Group=$group")
    [ -n "$wd" ] && props+=(-p "WorkingDirectory=$wd")
    local e
    while IFS= read -r -d '' e; do props+=(--setenv="$e"); done < <(jq -j '.data[] | ., "\u0000"' <<<"$env")
    while IFS= read -r -d '' e; do props+=(-p "EnvironmentFile=$e"); done < <(
      jq -j '.data[] | (if .[1] then "-" else "" end), .[0], "\u0000"' <<<"$files")
    systemd-run --quiet --collect --wait --pipe --unit="$name" "${props[@]}" \
      "$bin" "${args[@]}" "${RECOVERY_FLAGS[@]}" --init.reorg-to-batch="$BATCH" >"$logf" 2>&1 || rc=$?
    log "Log: $logf"
    check_rewind_log "$logf" "$rc"
  fi

  step "Starting $UNIT"
  systemctl start "$UNIT"
  if [ "$WAIT" = 1 ]; then verify; else log "Check it later with: $0 verify --rpc <node-url>"; fi
}

take_zfs_snapshot() {
  [ -n "$ZFS_DATASET" ] || return 0
  local snap
  snap="$ZFS_DATASET@elysium-recover-$(date -u +%Y%m%dT%H%M%SZ)"
  step "Snapshot"
  zfs snapshot "$snap" || die "couldn't snapshot $ZFS_DATASET"
  log "Took $snap: roll back with 'zfs rollback $snap' if needed."
}

# --- Main ---------------------------------------------------------------------

[ $# -gt 0 ] || { usage; exit 1; }
MODE=$1; shift
case "$MODE" in
  docker)  [ $# -gt 0 ] && [ "${1#-}" = "$1" ] || die "usage: $0 docker CONTAINER [options]"; CONTAINER=$1; shift ;;
  systemd) [ $# -gt 0 ] && [ "${1#-}" = "$1" ] || die "usage: $0 systemd UNIT [options]"; UNIT=$1; shift ;;
  check|verify) ;;
  -h|--help|help) usage; exit 0 ;;
  *) usage; exit 1 ;;
esac
while [ $# -gt 0 ]; do
  case "$1" in
    --rpc|--ref-rpc|--image|--batch|--zfs-snapshot|--stop-timeout|--rewind-timeout|--timeout|--container|--unit)
      [[ -n "${2:-}" && "$2" != --* ]] || die "$1 requires a value. See $0 --help." ;;
  esac
  case "$1" in
    --rpc) RPC=$2; shift ;;
    --ref-rpc) REF_RPC=$2; shift ;;
    --image) IMAGE=$2; shift ;;
    --batch) BATCH=$2; shift ;;
    --apply) APPLY=1 ;;
    --backup-done) BACKUP_DONE=1 ;;
    --zfs-snapshot) ZFS_DATASET=$2; shift ;;
    --no-wait) WAIT=0 ;;
    --ignore-entrypoint) IGNORE_ENTRYPOINT=1 ;;
    --stop-timeout) STOP_TIMEOUT=$2; shift ;;
    --rewind-timeout) REWIND_TIMEOUT=$2; shift ;;
    --timeout) VERIFY_TIMEOUT=$2; shift ;;
    --container) [ "$MODE" = check ] || die "--container is only for check"; CONTAINER=$2; shift ;;
    --unit) [ "$MODE" = check ] || die "--unit is only for check"; UNIT=$2; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option. See $0 --help." ;;
  esac
  shift
done

(( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4) )) || die "Bash 4.4 or newer is required"
need jq
for seconds in "$STOP_TIMEOUT" "$REWIND_TIMEOUT" "$VERIFY_TIMEOUT"; do
  [[ "$seconds" =~ ^[1-9][0-9]*$ ]] || die "timeouts must be positive whole seconds"
done
if [ -n "$ZFS_DATASET" ]; then need zfs; fi
if [ -n "$CONTAINER" ] && [ -n "$UNIT" ]; then die "use only one of --container and --unit"; fi

case "$MODE" in
  check)   need curl; diagnose; report_diagnosis ;;
  verify)  need curl; verify ;;
  docker)  docker_mode ;;
  systemd) systemd_mode ;;
esac
