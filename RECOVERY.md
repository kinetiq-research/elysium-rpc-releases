# Recover a testnet node broken by the EL1Read activation

Use [Elysium RPC v0.2.1](https://github.com/kinetiq-research/elysium-rpc-releases/releases/tag/v0.2.1)
to recover an Elysium testnet node (chain ID `99801`) that computed incorrect blocks.
The same procedure works with the Docker image and the Linux binary.

Replacing the executable alone leaves the incorrect blocks in the database. If the diagnosis confirms divergence, back up the node and rewind it once
to the last correct batch. It will fetch and
execute the remaining blocks automatically.

## Get the recovery tool

Use Bash 4.4 or newer, `curl`, `jq` and GNU coreutils. If you already cloned
this repository, run the commands from its root. Otherwise download the script
in an empty directory. The Linux binary archive does not include it.

```bash
curl -fsSL https://raw.githubusercontent.com/kinetiq-research/elysium-rpc-releases/v0.2.1/recover.sh -o recover.sh
```

Check the script against this guide before running it, especially with `sudo`.
If the digest differs, stop and fetch both files from the same revision.

```bash
echo 'ee0dcba3de8ea6b4362c3f3826c84fc718f574c90f6ab5d324cdae96ad9b9d50  recover.sh' | sha256sum -c - &&
  chmod +x recover.sh &&
  ./recover.sh check --rpc http://127.0.0.1:8547
```

The `check` command is read-only. Read its diagnosis before proceeding.
A successful exit means the check ran. Only `verify` tests readiness.

## Is your node affected?

EL1Read was enabled on testnet in two steps. Earlier builds could diverge at either step.

| Block | When | What happened | Affected builds |
|---|---|---|---|
| 36560780 | 2026-12-16 15:40 UTC | The chain owner scheduled EL1Read version 2 | Every node on vanilla Nitro |
| 36723025 | 2026-12-17 16:00 UTC | EL1Read version 2 activated | A node on an earlier Elysium build that runs the activated precompiles differently |

Investigate either of these symptoms before deciding whether to rewind.

- It stopped with `BlockHash from feed doesn't match locally computed hash`, perhaps in a restart
  loop, or it hangs: it shows as running but makes no blocks.
- Its hash at one of these checkpoints differs from the chain's. A node that doesn't read the feed
  can go wrong without any error.

  | Block | Hex | Hash on the chain |
  |---|---|---|
  | 36560780 | `0x22ddf8c` | `0x12f3a6216998b913dd9356bff7b760150d17b18732ba57c0bd8e92443c9447a0` |
  | 36560790 | `0x22ddf96` | `0x3cc47cdd6677806e013e455ab725c027323ce19cbb130d4466b4d94677d505c2` |
  | 36723025 | `0x2305951` | `0x0cddd8b2d612b5a4422fac1bd3aee47775ad078a7372424fc954a36001d0e79f` |

If the node's RPC doesn't answer, add `--container <name>` or `--unit <unit>` (with `sudo`)
to check the log. Use the RPC of the specific node you're recovering. A load balancer could
return another node's hashes.

Below block 36560780, installing `v0.2.1` and restarting is enough. From 36560780 through
36560789 the script checks the scheduling block itself. From 36560790 it checks that later
block, then also checks 36723025 once the node reaches it. If all applicable hashes match,
the node can upgrade without a rewind.

The rewind target depends on where the node went wrong:

| Evidence | Rewind to batch | Blocks kept up to |
|---|---|---|
| The hash at 36560780 or 36560790 differs, or only the mismatch log is available | `8624` | 36560678 |
| The hash at 36560790 matches and the one at 36723025 differs | `8720` | 36722329 |

The log's first visible `msgIdx` can be later than the first wrong block. When only the log is
available, the script chooses `8624` to cover both cases. This may replay more blocks and needs
the older state. If the diagnosis is unknown, confirm the chain and the database before
overriding it with `--batch`.

## Get the release

### Docker image

```sh
docker pull --platform linux/amd64 ghcr.io/kinetiq-research/elysium-rpc:v0.2.1
docker run --rm --platform linux/amd64 ghcr.io/kinetiq-research/elysium-rpc:v0.2.1 --version
```

The image digest is `sha256:aa3c33ae808cebaaccba7a9c344c7076b17250363e0465f5a1a4cc1db9a8749a`. It
runs `/usr/local/bin/nitro` as `user` (UID 1000) with its data in `/home/user/.arbitrum`: your
data directory must be writable by UID 1000.

### Linux archive

Run the following commands in an empty directory.

```sh
base=https://github.com/kinetiq-research/elysium-rpc-releases/releases/download/v0.2.1
curl -fSL "$base/elysium-rpc-v0.2.1-linux-amd64.tar.gz" -o elysium-rpc-v0.2.1-linux-amd64.tar.gz &&
  curl -fsSL "$base/SHA256SUMS" -o SHA256SUMS &&
  sha256sum -c SHA256SUMS &&
  tar -xzf elysium-rpc-v0.2.1-linux-amd64.tar.gz &&
  ./bin/nitro --version
```

`bin/nitro` has SHA-256 `12c869792cbc5608ceea49d9eedbd5d9db0395f9240a6d28566348a4a1a6787a`. Keep
`bin/` and `machines/` side by side: Nitro looks for `machines/` next to `bin/`. The binary needs
glibc 2.36 or newer (Debian 12, Ubuntu 23.04 and later).

Either way, expect `v0.2.1+4ed322b9b4d32e3e881fdf562582334300a0b586`.

Before you go on, check your flags:

- `--execution.el1read.hyperevm-url=<URL>` is optional: it answers HyperEVM's own HyperCore reads
  in `eth_call`, using a HyperEVM testnet RPC (parent chain 998). Use a separate endpoint from
  `--parent-chain.connection.url`. The node refuses to start if the endpoint is on another chain or
  doesn't answer within 30 seconds, so check it before the rewind. Replaying blocks doesn't need it.
- `--node.inbox-reader.max-blocks-to-read` can't be below
  `--node.inbox-reader.default-blocks-to-read` (100 by default).

## Recover with the script

[`recover.sh`](recover.sh) supports Docker (`docker run` or Docker Compose) and systemd.
Without `--apply` it prints a plan and leaves the node untouched. It may pull the image to
check its version. The plan hides RPC URLs, argument values and environment values. Inspect
the original command locally and keep raw node logs private.

- **Docker** requires `timeout` from GNU coreutils. Both runs reuse the container's network and
  `--add-host` entries. The release image sets the user. Custom resource limits and ulimits
  are not copied. Recover by hand for multiple networks, a shared network namespace,
  `--rm`, or custom runtime settings that the node depends on. Verify that the actual database
  is on a mounted volume or bind mount.
- **systemd** requires `busctl` with JSON support and a single `ExecStart` pointing directly
  at the release binary. Run `sudo systemctl daemon-reload` after changing the unit.
  The script reads the loaded arguments, `Environment` and `EnvironmentFile` from systemd.
  Use the manual steps for wrappers or special startup commands.

```sh
./recover.sh docker <container>  --rpc http://127.0.0.1:8547    # docker run or Docker Compose
sudo ./recover.sh systemd <unit> --rpc http://127.0.0.1:8547    # binary under systemd
```

`--rpc` is the node's JSON-RPC as seen from the host. When the plan looks right, run it again with
`--apply` and either `--backup-done` (you have backed up the data) or `--zfs-snapshot <dataset>`
(it snapshots the dataset for you). It then:

1. Checks the release. Docker pulls the operator image by the digest above. Use `--image`
   to override it. For systemd, install the binary and point `ExecStart` at it first.
2. Diagnoses the node from its RPC or log and picks the batch. Use `--batch N` to override it.
3. Stops the node, waits up to 5 minutes for it to exit and takes the requested snapshot.
4. Runs the rewind once if needed and checks its exit code and log.
5. Starts the node on the release or hands control back to Compose.
   - With `docker run`, the script renames the old container to `<container>-pre-recovery`
     and adds a timestamp if that name is taken. It keeps the old container stopped for rollback
     and starts a new one with the original arguments, volumes, ports, network, environment,
     logging and restart policy.
   - With Docker Compose, set the service's `image:` after the rewind and run
     `docker compose up -d --force-recreate <service>`. Then run `./recover.sh verify --rpc <url>`.
   - With systemd, the script starts the unit.
6. For `docker run` and systemd, [verifies catch-up and hashes](#4-verify-before-serving-traffic).
   With `--no-wait`, run `./recover.sh verify` separately before restoring traffic.

If the rewind fails, the node stays stopped. Docker's restart policy stays disabled.
Inspect the rewind log before retrying. To roll back, restore the backup first, then restore
the original policy with the `docker update --restart` command from the plan. Never run two
containers against the same data directory.

## Recover by hand

### 1. Stop the node and back it up

The rewind deletes blocks, so take a backup first. A node that hung on the error can take your
whole stop timeout and then be killed: that's fine.

- Docker Compose: `docker compose stop <service>`
- `docker run`: `docker update --restart=no <container> && docker stop -t 300 <container>`
- systemd: `sudo systemctl stop <unit>`
- Kubernetes: scale the node to 0.

A filesystem snapshot (ZFS, LVM, your cloud's disk snapshot) is quickest; otherwise copy the data
directory (`/home/user/.arbitrum` in the container, `~/.arbitrum` for a binary, unless you set
`--persistent.global-config`). Then point the node at the release **without starting it**: in
Docker Compose set the service's `image:` to `ghcr.io/kinetiq-research/elysium-rpc:v0.2.1`; for
a binary, point the service at the new `bin/nitro`.

### 2. Rewind

Run the release once with your usual flags (command-line flags and `--conf.file`) plus these three,
outside any restart policy and with no ports published. It rewinds and exits in seconds.

```
--node.transaction-streamer.shutdown-on-blockhash-mismatch=false --init.reorg-to-batch=<batch> --init.then-quit
```

The first flag is needed: Nitro executes the wrong blocks it has stored again before it rewinds,
and without the flag the 11th mismatch blocks the rewind and the run hangs. Use it only for this
run: on a node in service it would let the node serve blocks the chain doesn't have.

- **Docker Compose.** Arguments to `docker compose run` replace the service's `command:`, so list
  your usual flags first:

  ```sh
  docker compose run --rm --no-deps <service> <your usual flags> \
    --node.transaction-streamer.shutdown-on-blockhash-mismatch=false \
    --init.reorg-to-batch=<batch> --init.then-quit
  echo "exit $?"
  ```

- **`docker run`.** `docker inspect -f '{{join .Config.Cmd " "}}' <container>` prints your usual
  flags, which can contain credentials. Keep this output private. `--volumes-from` mounts
  the old container's volumes. Repeat its `--network`, `--add-host` and environment options
  before the image name for both the rewind and the restart. If your old image's entrypoint
  added flags, add them too: this image's entrypoint is `nitro` alone.

  ```sh
  docker run --rm --volumes-from <container> ghcr.io/kinetiq-research/elysium-rpc:v0.2.1 \
    <your usual flags> \
    --node.transaction-streamer.shutdown-on-blockhash-mismatch=false \
    --init.reorg-to-batch=<batch> --init.then-quit
  echo "exit $?"
  ```

- **Binary.** Run it as the user the service runs as, or files the run writes become unreadable to
  the service. `systemctl cat <unit>` shows its `ExecStart` and `User`:

  ```sh
  sudo -u <user> /path/to/bin/nitro <your usual flags> \
    --node.transaction-streamer.shutdown-on-blockhash-mismatch=false \
    --init.reorg-to-batch=<batch> --init.then-quit
  echo "exit $?"
  ```

- **Kubernetes.** Run the same command once as a `Job` with `restartPolicy: Never` on the node's
  volume.

The rewind succeeded only if both are true:

- it exited with code 0;
- its log has `Large chain reorg detected number=36,560,678` (batch `8624`) or
  `number=36,722,329` (batch `8720`), and doesn't have `reorg target block not found`. That
  message also exits with code 0, but nothing was rewound.

These are expected: one `BlockHash from feed doesn't match` for each stored wrong block before the
rewind, and `Failed to journal state snapshot ... missing` while it exits (the snapshot is a cache
that rebuilds itself).

If it fails with `attempted to reorg to future batch count`, the node never read that batch: use
`<N-1>`, N being the last `sequencerBatchCount` in its `InboxTracker` log lines. If it fails with
`missing parent` (no saved state that old, possible on a non-archive node) or hangs, restore the
backup and follow the [snapshot or resync steps](#if-the-rewind-state-is-missing).

### 3. Start the node: it backfills the missing blocks itself

Start the node normally, without the three flags: `docker compose up -d <service>`, your usual
`docker run` with the new image (after `docker rm <container>`), or `sudo systemctl start <unit>`.

You don't need to do anything else to fill the gap. The rewind removed every block after the batch,
and the node now reads those batches again from the parent chain, executes them, and then follows
the feed. Catch-up time depends on disk throughput, parent RPC limits and the number of blocks to replay.
A pruned node may first log `recovering block state` while it rebuilds the state at the rewind point.

Keep the node out of service until it has caught up and step 4 passes.

### 4. Verify before serving traffic

Run against the individual node. Use a trusted, independent testnet reference.
The example shows the default reference explicitly. Keep credentials out of
command arguments. Use a local authenticated proxy for private upstreams.

```bash
local_rpc=http://127.0.0.1:8547
reference=https://rpc-elysium-testnet.t.conduit.xyz
./recover.sh verify --rpc "$local_rpc" --ref-rpc "$reference" --timeout 14400
```

Wait for `Verified` and exit code 0. The script checks the local build, chain
99801 on both endpoints, and the local hashes at 36560790 and 36723025.
It requires two samples with both heads advancing and at most five blocks
apart. It compares the block five below the lower head at the same height on
both RPCs. A missing reference, missing hash, mismatch or timeout fails the
check. Verification makes no changes to the database.

If the node is catching up, leave it running and repeat `verify` later.
If the reference fails, check it independently or choose another trusted
`--ref-rpc`. A timeout alone is no reason to repeat the rewind. Investigate
a persistent mismatch before restoring a backup.

To inspect the recent comparison by hand, use the same shell variables above.

```bash
(
  set -euo pipefail
  rpc() {
    curl -fsS --max-time 10 "$1" -H 'content-type: application/json' \
      -d "$(jq -nc --arg m "$2" --argjson p "$3" '{jsonrpc:"2.0",id:1,method:$m,params:$p}')"
  }
  height() { rpc "$1" eth_blockNumber '[]' | jq -er '.result | select(test("^0x[0-9a-fA-F]+$"))'; }
  a=$(height "$local_rpc")
  b=$(height "$reference")
  block=$(printf '0x%x' "$(( (a < b ? a : b) - 5 ))")
  for url in "$local_rpc" "$reference"; do
    rpc "$url" eth_getBlockByNumber "[\"$block\",false]" |
      jq -er '[.result.number, .result.hash] | select(all(.[]; type == "string")) | @tsv'
  done
)
```

Both lines should show the same block number and hash. The manual comparison
alone cannot establish that the heads are advancing. Until the node has read
the parent batches, RPC calls using `safe` or `finalized` may return block
errors. Check those tags before restoring clients that depend on them.

## If the rewind state is missing

If the log shows `missing parent` or `reorg target block not found`, leave
the affected node stopped. Keep the original backup and rewind log.

1. If the network operator supplies a trusted **99801** snapshot, confirm its
   height, block hash, archive coverage, storage format and checksum. Restore
   it into a separate empty directory with the correct ownership. Verify its
   block hash against the reference and run step 4 after catch-up. A snapshot
   from the divergent chain will reproduce the fault.
2. Without a usable snapshot, follow the [fresh installation guide](README.md#start-a-testnet-archive-node)
   on a new disk or host. Sync from genesis using an archive parent RPC. Do
   not run empty initialization against the old database. Keep the old service
   disabled and switch traffic only after verification succeeds.

If an indexer consumed divergent blocks, pause it and compare stored hashes
with the recovered node. Roll back to a confirmed common block at or before
the retained height for your batch, discard later derived records and replay
from the next block. Check the indexer's latest processed hash before resuming.
