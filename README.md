# Elysium RPC releases

**v0.2.1** runs on Elysium testnet (chain ID `99801`). The Linux archive and
Docker image both target x86-64 and report a version starting with `v0.2.1+4ed322b9`.

See the [release notes](https://github.com/kinetiq-research/elysium-rpc-releases/releases/tag/v0.2.1) for download availability and checksums.

| Your node | Start here |
| --- | --- |
| Stopped or restarting after a block hash mismatch | [Diagnose and recover](RECOVERY.md) before serving traffic |
| Already running on testnet | [Upgrade using existing data](#upgrade-an-existing-node) |
| New host with an empty disk | [Start an archive node with Docker Compose](#start-a-testnet-archive-node) |

If your database contains divergent blocks, replacing the executable alone
will leave those blocks in place. Back up your data before recovery.

## Download and verify

[Download the archive](https://github.com/kinetiq-research/elysium-rpc-releases/releases/download/v0.2.1/elysium-rpc-v0.2.1-linux-amd64.tar.gz) · [SHA256SUMS](https://github.com/kinetiq-research/elysium-rpc-releases/releases/download/v0.2.1/SHA256SUMS) · [Release notes](https://github.com/kinetiq-research/elysium-rpc-releases/releases/tag/v0.2.1)

### Linux archive

In an empty directory on Linux with glibc 2.36 or newer, run the following commands.

```sh
base=https://github.com/kinetiq-research/elysium-rpc-releases/releases/download/v0.2.1
curl -fSL "$base/elysium-rpc-v0.2.1-linux-amd64.tar.gz" -o elysium-rpc-v0.2.1-linux-amd64.tar.gz &&
  curl -fsSL "$base/SHA256SUMS" -o SHA256SUMS &&
  sha256sum -c SHA256SUMS &&
  tar -xzf elysium-rpc-v0.2.1-linux-amd64.tar.gz &&
  ./bin/nitro --version
```

The checksum check should print `OK`. Keep `bin/` and `machines/` together so the
node can find its replay files.

### Docker image

Check the pull output against the expected digest
`sha256:aa3c33ae808cebaaccba7a9c344c7076b17250363e0465f5a1a4cc1db9a8749a`.

```sh
docker pull --platform linux/amd64 ghcr.io/kinetiq-research/elysium-rpc:v0.2.1
docker run --rm --platform linux/amd64 ghcr.io/kinetiq-research/elysium-rpc:v0.2.1 --version
```

## Start a testnet archive node

Use this path for a **new, empty database**. Existing nodes should follow the
[upgrade steps](#upgrade-an-existing-node) or [recovery guide](RECOVERY.md).
The [Compose example](testnet/compose.yaml) follows Elysium testnet (`99801`)
on HyperEVM testnet (`998`). You need no wallet, validator keys or HyperLiquid
node to sync. See [live HyperCore reads](#enable-live-hypercore-reads) for optional RPC support.

### 1. Prepare the host

- Use Linux x86-64, Docker Engine with Compose v2 or newer, Bash 4.4+, Git,
  `curl`, `jq` and GNU coreutils. Run the commands in Bash with local Docker access.
- For planning, allow 16 vCPUs, 128 GiB RAM and 500 GiB of SSD storage as a
  starting estimate for an archive host. Size for your query load, monitor disk
  growth and reserve separate backup space.
- Get an **archive HyperEVM testnet RPC** reachable from Docker. It must serve
  historical state and logs from parent block `63983746` onward. The example
  requests up to 1,000 blocks per log query. If your provider allows less, lower
  `--node.inbox-reader.max-blocks-to-read` and set
  `--node.inbox-reader.default-blocks-to-read` at or below that limit.
- Allow outbound HTTPS and WSS to your parent provider and the Conduit services
  in the Compose file. No inbound internet ports are needed.

Clone the release onto the intended data disk. Compose pins the image by digest.

```bash
git clone --branch v0.2.1 --depth 1 https://github.com/kinetiq-research/elysium-rpc-releases.git
cd elysium-rpc-releases/testnet
echo '24b4618519f4d381dbd49fd2ceb46320e3b6484ce8228fb0d64cc47c5f9cbb59  chainInfo.json' | sha256sum -c -
docker compose pull rpc
docker run --rm --platform linux/amd64 "$(docker compose config --images)" --version
```

Expect `chainInfo.json: OK` and a version starting with `v0.2.1+4ed322b9`.
The [chain configuration](testnet/chainInfo.json) comes from
[Conduit](https://api.conduit.xyz/file/v1/arbitrum/chaininfo/elysium-testnet).
Stop on a mismatch.

### 2. Configure the parent RPC

Run once in `testnet/`. This prompts without echoing the URL and stores it in
`rpc.json`, readable only by UID 1000 and root. Keep that file and node logs
private. Check that UID 1000 is trusted on the host.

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

The node downloads batches from the AnyTrust DAS and follows the signed feed
for low latency. It forwards `eth_sendRawTransaction` to the testnet RPC.
Set `--execution.forwarding-target=null` for read-only operation. To serve live
HyperCore reads, see [EL1Read setup](#enable-live-hypercore-reads).

### 3. Initialize once and sync

Confirm that `data/` is empty on the intended disk. The first command initializes
the database from genesis and exits. Normal starts disable empty initialization.
Never export `ELYSIUM_BOOTSTRAP` or put it in `.env`.

```bash
ELYSIUM_BOOTSTRAP=true docker compose run --rm --no-deps rpc &&
  docker compose up -d rpc &&
  docker compose logs --tail=50 -f rpc
```

Press Ctrl-C to leave the log viewer. Subsequent starts use only
`docker compose up -d rpc`. Stop cleanly with `docker compose stop rpc`.

HTTP listens on `http://127.0.0.1:8547` and WebSocket on `ws://127.0.0.1:8546`
on the host. Both expose `eth`, `net` and `web3` on loopback. Keep traffic off
the node until verification passes.

### 4. Verify catch-up

```bash
curl -fsS http://127.0.0.1:8547 -H 'content-type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"eth_chainId","params":[]}' |
  jq -er '.result | select(. == "0x185d9")' &&
  ../recover.sh verify --rpc http://127.0.0.1:8547 --timeout 86400
```

Expect chain `99801` and a final `Verified` message. A genesis sync may take
days depending on parent RPC limits, CPU and disk. Rerun `verify` if the wait
expires while the head is advancing. Leave the database in place.

- **No progress at startup.** Check UID 1000 permissions, provider rate limits
  and archive access. `eth_getCode` for bridge
  `0x36dAbc3CEE2E1084B7d04c8015Ef68Cac78f4f37` at `0x3d05082` on the parent
  must return nonempty code. A provider that only serves recent blocks cannot bootstrap.
- **Missing batches.** Check `https://das-elysium-testnet.t.conduit.xyz/health`
  and the failed batch hash in the logs. A failing health check alone does
  not establish which batches are unavailable. Escalate persistent retrieval
  failures with the block, batch number and redacted error.
- **Hash mismatch.** Stop serving requests and follow [recovery](RECOVERY.md).
  Never disable mismatch detection on a serving node.

## Upgrade an existing node

1. Check the version as shown above. If you serve live HyperCore reads, check
   [the HyperEVM connection](#enable-live-hypercore-reads) before restarting.
2. Stop the node and back up its data and configuration.
3. Point your service at the new `bin/nitro` or Docker image. Keep the existing data directory.
4. Restart the service and [verify catch-up and block hashes](RECOVERY.md#4-verify-before-serving-traffic)
   before restoring traffic.

## Enable live HyperCore reads

Each block records the HyperCore answers its transactions used. Your node replays
these answers during sync without a separate live data connection.

To serve live HyperCore reads in `eth_call`, `eth_estimateGas`, and
`eth_createAccessList`, set `--execution.el1read.hyperevm-url` to a HyperEVM
testnet JSON-RPC endpoint on parent chain `998`.

| Reads | With `--execution.el1read.hyperevm-url` | Without |
| --- | --- | --- |
| HyperEVM precompiles (`0x800` through `0x814` except `0x809`) | Latest HyperEVM state | Call reverts |
| Elysium precompiles (`0x8EF` through `0x8FF`) | Call reverts | Call reverts |

The node answers calls within four blocks of its head using the latest HyperEVM
block. Values can change between a call and execution of a transaction.

### 1. Choose a HyperEVM testnet RPC

Use a provider or a [Hyperliquid testnet non-validator](https://github.com/hyperliquid-dex/node)
with its EVM RPC enabled. Choose an endpoint separate from the archive RPC
to keep user traffic from slowing down synchronization. It must support
batched `eth_call` requests and return chain ID `0x3e6` (998) within 30 seconds.

### 2. Configure the connection

For Docker Compose, add the `execution` object alongside `parent-chain` in
`testnet/rpc.json`. Keep the existing archive URL and file permissions.

```json
{
  "parent-chain": {"connection": {"url": "https://your-archive-endpoint.example"}},
  "execution": {"el1read": {"hyperevm-url": "https://your-live-endpoint.example"}}
}
```

Replace both example URLs before restarting. In a container, `localhost`
refers to the container itself. Use a URL reachable from the container.
Keep credentials out of shell history and version control. The node will
refuse to start if its live endpoint is unavailable or on the wrong chain.

### 3. Check live reads

With the node at the chain head, a HyperCore read through Elysium returns HyperEVM's answer. This
asks for the oracle price of perp asset 0 (`0x807`) from both endpoints. Set `live_rpc` to a local HyperEVM proxy URL, such as `http://127.0.0.1:3001/evm`. Keep keys out of command arguments.

```sh
q='{"jsonrpc":"2.0","id":1,"method":"eth_call","params":[{"to":"0x0000000000000000000000000000000000000807","data":"0x0000000000000000000000000000000000000000000000000000000000000000"},"latest"]}'
curl -s http://127.0.0.1:8547 -H 'content-type: application/json' -d "$q"
curl -s "$live_rpc" -H 'content-type: application/json' -d "$q"
```

Both responses should contain a `result`. Prices can move between blocks. Without the
flag, the first call fails with `execution reverted: error EL1ReadUnavailable(2)`.

A transaction that reads HyperCore must declare its reads in its access list: get it from
`eth_createAccessList` (check that result's `error` field too), and pass it to `eth_estimateGas`.
If HyperEVM doesn't answer a read, the call is more than 4 blocks from the head, or it makes 128 or
more distinct reads, both return an error rather than a result for a path the transaction may not
take.
