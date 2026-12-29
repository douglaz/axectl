# axectl

Command-line tool to discover, monitor and control Bitaxe and NerdQAxe miners running AxeOS
firmware. It is made for home fleets and for scripts.

- **Settings are verified.** axectl reads reportable settings back from the device after a write
  and exits non-zero unless every targeted device applied them (write-only secrets such as passwords
  cannot be read back by the firmware).
- **Dangerous values are refused** before anything is sent: voltage, frequency and temperature
  limits outside a safe range, a mistyped Bitcoin address, or a blank pool.
- **Temperature and hashrate alerts** keep working when a device drops off the network and returns.
- **JSON output** (`--format json`) for scripts and monitoring systems.

## Install

### Install script (Linux and macOS)

```bash
curl -fLO https://github.com/douglaz/axectl/releases/download/latest-master/axectl.sh
chmod +x axectl.sh
./axectl.sh discover
```

`axectl.sh` installs the latest build in `~/.local/share/axectl/bin` and runs it with your
arguments. Use it in place of `axectl` in the commands below.

- Once a day it compares the installed build with the published SHA-256 checksum and updates if
  they differ. It verifies each download before it unpacks it.
- If the update server cannot be reached or a checksum does not match, it keeps running the
  installed version and tries again an hour later.
- Set `AXECTL_INSTALL_DIR` to install somewhere else, or `AXECTL_VERSION` to pin a release tag
  instead of following `latest-master`.

**If your copy is from before December 2026, download it again.** Older copies never updated the
installed binary and did not verify downloads. The script does not update itself.

### Manual download

The [releases page](https://github.com/douglaz/axectl/releases) has archives for Linux (static,
x86_64 and ARM64), macOS (Intel and Apple Silicon) and Windows (x86_64). Download an archive and
the `checksums.txt` of the same release. These commands unpack and run it only if its checksum
matches:

```bash
grep ' axectl-linux-x86_64\.tar\.gz$' checksums.txt | sha256sum --check --strict - &&
  tar -xzf axectl-linux-x86_64.tar.gz &&
  ./linux-x86_64/axectl --help
```

On macOS, use the macOS archive and folder names, and `shasum -a 256` in place of `sha256sum`.

### Nix

```bash
nix run 'git+https://github.com/douglaz/axectl.git'
```

## Quick start

```bash
axectl discover                                    # find miners and remember them
axectl list                                        # known devices with live statistics
axectl monitor --temp-alert 75 --hashrate-alert 10 # watch continuously, with alerts
```

`discover` uses mDNS and a network scan. Give it a range with `--network 192.168.1.0/24`. Only
private, loopback, link-local and shared (`100.64.0.0/10`) networks are scanned (IPv4 up to a /16,
IPv6 up to 1,000 addresses), never public addresses (including cached ones). Found
devices are kept in the cache directory of your platform, or in the one you set with `--cache-dir`:

| Platform | Default directory |
|---|---|
| Linux | `$XDG_CACHE_HOME/axectl/devices`, or `~/.cache/axectl/devices` if that is not set |
| macOS | `~/Library/Caches/axectl/devices` |
| Windows | `%LOCALAPPDATA%\axectl\devices` |

## Control one device

Use the device name or its IP address. If several devices share the name, use the address:

```bash
axectl control bitaxe-401 show-config
axectl control bitaxe-401 set-fan-speed 80         # switches the fan to manual control
axectl control bitaxe-401 update-settings '{"frequency": 525, "coreVoltage": 1150}'
axectl control bitaxe-401 update-settings '{"stratumURL": "pool.example.com", "stratumPort": 3333}' --restart
axectl control 192.168.1.100 restart
```

On most firmware, pool, WiFi and hostname changes take effect only after a restart. `--restart`
restarts the device once it has applied the change.

`update-firmware` and `update-axe-os` are refused, because axectl cannot upload an image yet. Use the
web page of the device.

## Control many devices

Choose devices with `--all`, `--device-type` or `--ip-address`; the last two can be repeated.
Commands that change devices ask for confirmation unless you add `--force`. With `--format json`
there is no prompt, so they are refused without `--force`.

```bash
axectl bulk show-config --all
axectl bulk set-fan-speed 80 --device-type bitaxe-ultra
axectl bulk update-settings '{"frequency": 500}' --ip-address 192.168.1.100
axectl bulk update-bitcoin-address <address> --all --restart
```

`update-bitcoin-address` sets each device's pool user to `<address>.<hostname>`, so the pool shows
every miner as its own worker.

## Settings and limits

`update-settings` takes the firmware's own setting names, such as `stratumURL`, `stratumPort`,
`stratumUser`, `stratumPassword`, the same four with a `fallback` prefix (`fallbackStratumURL`),
`ssid`, `wifiPass`, `hostname`, `frequency` (MHz), `coreVoltage` (mV), `fanspeed` (%) and
`autofanspeed`. An older name such as `poolurl` is refused with the name to use instead.

| Setting | Accepted range |
|---|---|
| `coreVoltage` | 900-1300 mV |
| `frequency` | 50-1000 MHz |
| Fan speed, also the minimum for automatic control | 20-100 % |
| Overheat limit | 40-85 °C |
| Fan target temperature | 35-75 °C |

These limits are the same for every board, so an accepted value can still be too high for yours.
`autofanspeed` 0 (manual control) needs a `fanspeed` in the same change.
Set `fallbackStratumURL` to `""` to turn the fallback pool off on flat-pool firmware (NerdQAxe++
and AxeOS before v2.15).

Each device is reported as `updated`, `not applied (device ignored it)` or `error`.

## MCP server

`axectl mcp-server` offers discovery, statistics and device control to Model Context Protocol
clients over standard input and output. Its tools can restart devices and change their settings, so
connect only clients you trust.

## Development

```bash
nix develop
cargo build --release    # static binary in target/x86_64-unknown-linux-musl/release/
cargo test
bash tests/axectl_sh_test.sh
bash tests/publish_step_test.sh
```

Before you open a pull request, run `cargo fmt --all` and
`cargo clippy --all-targets --all-features -- -D warnings`.

## More information

- All commands and options: `axectl --help` and `axectl <command> --help`
- Code conventions: [CONVENTIONS.md](CONVENTIONS.md)
- Bugs and questions: [GitHub issues](https://github.com/douglaz/axectl/issues)

License: MIT
