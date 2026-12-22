# Elysium testnet archive node

Use [Docker Compose](compose.yaml) for a **new, empty database** on chain `99801`.
With existing data, follow the [upgrade](../README.md#upgrade-an-existing-node) or [recovery](../RECOVERY.md) guide.

## 1. Prepare the host

- Linux x86-64, Docker Compose v2, access to the GHCR image, Bash 4.4+, Git, `curl`, `jq` and GNU coreutils.
- Plan for 16 vCPUs, 128 GiB RAM and 500 GiB SSD to start. Monitor disk growth and reserve backup space.
- Use an **archive HyperEVM testnet RPC** (chain `998`) with historical state and logs from block `63983746`. Allow outbound HTTPS and WSS from Docker.

Run in Bash on the data disk. Stop if the checksum fails or the version doesn’t start with `v0.2.1+4ed322b9`.

```bash
git clone --branch v0.2.1 --depth 1 https://github.com/kinetiq-research/elysium-rpc-releases.git &&
  cd elysium-rpc-releases/testnet &&
  echo '24b4618519f4d381dbd49fd2ceb46320e3b6484ce8228fb0d64cc47c5f9cbb59  chainInfo.json' | sha256sum -c - &&
  docker compose pull rpc &&
  docker run --rm --platform linux/amd64 "$(docker compose config --images)" --version
```

## 2. Configure the archive RPC

Run once in `testnet/`. The hidden prompt saves the URL in `rpc.json`.
Only proceed if you trust UID 1000 on this host. Keep the file and logs private.

```bash
(
  set -euo pipefail
  if [[ -e rpc.json || -e data ]]; then echo 'Use a fresh directory'; exit 1; fi
  sudo -v
  set +x
  read -rsp 'HyperEVM testnet archive URL: ' parent
  echo
  test -n "$parent"
  sudo install -d -m 700 -o 1000 -g 1000 data
  sudo install -m 600 -o 1000 -g 1000 /dev/null rpc.json
  printf '%s' "$parent" | jq -Rs '{"parent-chain":{"connection":{"url":.}}}' | sudo tee rpc.json >/dev/null
  docker compose config --quiet
)
```

If your provider limits log queries to fewer than 1,000 blocks, lower
`--node.inbox-reader.max-blocks-to-read` and keep `--node.inbox-reader.default-blocks-to-read` at or below it.
For read-only RPC, set `--execution.forwarding-target=null`.

## 3. Initialize once and sync

**Check that `data/` is empty.** Never export `ELYSIUM_BOOTSTRAP` or save it in `.env`.

```bash
ELYSIUM_BOOTSTRAP=true docker compose run --rm --no-deps rpc &&
  docker compose up -d rpc
```

Check progress with `docker compose logs --tail=50 -f rpc`.
For subsequent starts use only `docker compose up -d rpc`. Stop with `docker compose stop rpc`.

## 4. Verify catch-up

HTTP and WebSocket listen on `127.0.0.1` ports `8547` and `8546` respectively.
Wait for `Verified` before serving traffic.

```bash
../recover.sh verify --rpc http://127.0.0.1:8547 --timeout 86400
```

Initial sync can take days. If verification times out while the head advances, leave the node running and repeat the check.
For [startup or missing batch errors](https://github.com/kinetiq-research/elysium-rpc-releases/blob/v0.2.1/README.md#4-verify-catch-up), check archive access and the failed batch.
For a hash mismatch, [follow recovery](../RECOVERY.md).

## Enable live HyperCore reads

Skip this step if you only need to sync. For live calls, add `execution` to `rpc.json` and restart with `docker compose restart rpc`.
Keep the archive URL and file permissions. Use a separate endpoint reachable from Docker
that supports batched `eth_call` and returns chain ID `998` within 30 seconds.

```json
{
  "parent-chain": {"connection": {"url": "https://your-archive-endpoint.example"}},
  "execution": {"el1read": {"hyperevm-url": "https://your-live-endpoint.example"}}
}
```

Live reads work within four blocks of the head. See [supported reads, limits and a test call](https://github.com/kinetiq-research/elysium-rpc-releases/blob/v0.2.1/README.md#enable-live-hypercore-reads).
