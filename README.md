# Elysium RPC releases

[**v0.2.1**](https://github.com/kinetiq-research/elysium-rpc-releases/releases/tag/v0.2.1) · Elysium testnet (chain ID `99801`) · Linux x86-64

**Block hash mismatch or restart loop?** Follow the [recovery guide](RECOVERY.md) first.
Upgrading alone won’t repair divergent blocks.

## Download and verify

Download the [Linux archive](https://github.com/kinetiq-research/elysium-rpc-releases/releases/download/v0.2.1/elysium-rpc-v0.2.1-linux-amd64.tar.gz) and [SHA256SUMS](https://github.com/kinetiq-research/elysium-rpc-releases/releases/download/v0.2.1/SHA256SUMS)
into an empty directory on a host with glibc 2.36 or newer.

```sh
sha256sum -c SHA256SUMS &&
  tar -xzf elysium-rpc-v0.2.1-linux-amd64.tar.gz &&
  ./bin/nitro --version
```

Expect `OK` and a version starting with `v0.2.1+4ed322b9`. Keep `bin/` and `machines/` together.

**Docker** requires access to `ghcr.io/kinetiq-research/elysium-rpc:v0.2.1`.
The [Compose file](testnet/compose.yaml) pins the image by digest.

## Start a testnet archive node

Follow the [Docker Compose guide](testnet/README.md) with an empty data directory
and an archive HyperEVM testnet RPC (chain ID `998`).

## Upgrade an existing node

1. Stop the node and back up its data and configuration.
2. Switch to the verified binary or image and restart with the existing data directory.
3. [Verify catch-up and block hashes](RECOVERY.md#4-verify-before-serving-traffic) before restoring traffic.

## Enable live HyperCore reads

Sync replays recorded reads. For live calls, [configure a separate HyperEVM endpoint](testnet/README.md#enable-live-hypercore-reads).

## License

Kinetiq’s original guides, scripts, tests, and configuration in this repository are [MIT licensed](LICENSE).
The Nitro binary and Docker image retain their upstream licenses. See `LICENSE.md` and `licenses/` in the release archive.
