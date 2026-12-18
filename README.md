# mullscale

**Run the Mullvad VPN app and Tailscale at the same time on macOS and Linux.**
Your internet traffic goes through Mullvad and your tailnet keeps working. That holds through
connects, disconnects, relay switches, sleep/wake, and reboots, with nothing to babysit.

```bash
curl -fsSL https://raw.githubusercontent.com/wiztek-llc/mullscale/main/install.sh | bash
```

It asks for your password once (to install a firewall exception), then prints a health check. On macOS:

```
Apps
  ✓ Mullvad: connected
  ✓ Tailscale: running (100.64.0.10)
  ✓ tailscale CLI matches the app (1.106.4)
Settings
  ✓ Mullvad DNS content blockers off
Services
  ✓ firewall guard daemon loaded
  ✓ Tailscale watcher loaded
  ✓ firewall exception active on utun16
  ✓ MagicDNS resolver for tail1234.ts.net
Live tests
  ✓ Tailscale transport → nas.tail1234.ts.net
  ✓ system traffic → 100.64.0.20
  ✓ MagicDNS nas.tail1234.ts.net → 100.64.0.20
  ✓ public DNS works
  ✓ internet goes through Mullvad (se-sto-wg-001)

All good.
```

## Usage

| Command | What it does |
|---|---|
| `mullscale` | Health check with live end-to-end tests |
| `mullscale fix` | Reload the firewall and routing rules on Linux. On macOS, reload the firewall exception and relaunch Tailscale. |
| `mullscale install` | Install, update, or repair (idempotent) |
| `mullscale uninstall` | Remove everything |
| `mullscale logs` | Follow both service logs (macOS) |

## Requirements

For Linux, see [Linux](#linux).

- macOS 13 or newer (tested on macOS 26/27, Apple Silicon)
- The [Mullvad VPN app](https://mullvad.net/download), **2026.x or newer recommended**
  (2025.x builds can wrongly decide a macOS 27 Mac is offline and block all traffic)
- [Tailscale](https://tailscale.com/download/mac): the standalone or App Store app. The open-source `tailscaled`
  works for the firewall/DNS parts.

No other dependencies: only tools that ship with macOS (bash, awk, pfctl, plutil, osascript).

## Why they break, and what mullscale does about it

| Symptom | Root cause | Fix |
|---|---|---|
| Tailnet IPs time out (ssh, ping, web UIs hang) whenever Mullvad is on | Mullvad's kill switch is a pf ruleset that ends in `block drop quick`. Anything not leaving through Mullvad's tunnel is dropped, including Tailscale's `utun`. | **Firewall guard** (root LaunchDaemon). It loads `pass quick on <tailscale-utun> all no state` and `no nat on <tailscale-utun>` into the `com.apple/mullscale` anchor. macOS's stock `pf.conf` evaluates `com.apple/*` before the `mullvad` anchor that Mullvad appends, so this runs first. |
| `*.ts.net` names don't resolve | Mullvad takes over the system DNS | `/etc/resolver/<tailnet>.ts.net` → `100.100.100.100` (Tailscale's resolver) |
| After a reboot, or after connecting Mullvad, Tailscale says *Running* but nothing works | Tailscale's network extension pins its transport to the default interface at the moment it started. Mullvad then firewalls that interface. `tailscale debug rebind`, `restun` and `down`/`up` don't recover it ([tailscale#21781](https://github.com/tailscale/tailscale/issues/21781)). | **Tailscale watcher** (user LaunchAgent). When Mullvad changes state, and every 60s while connected, it pings tailnet peers. If they're unreachable it relaunches Tailscale, which restarts the extension (~10s). It leaves Tailscale alone if you quit it or turned it off. |
| Mullvad DNS breaks, or random hosts don't resolve | Mullvad's DNS content blockers use `100.64.0.x` resolvers, inside Tailscale's `100.64.0.0/10` | The installer switches Mullvad to default DNS |
| `tailscale` CLI errors (`400 Bad Request`, version mismatch) | A Homebrew `tailscale` CLI that doesn't match the app | Installs a tiny wrapper around the app's own CLI (symlinking the app binary crashes it) |

### Security model

- The exception is **pinned to Tailscale's interface**. It does not allow "100.64.0.0/10 anywhere",
  so a hostile network handing out CGNAT addresses on Wi-Fi can't use it to get around Mullvad.
- Everything else stays behind Mullvad's kill switch, including DNS. Lockdown mode keeps working.
- Tailscale's own transport (control plane, DERP, peer UDP) goes **inside** Mullvad, so your ISP or
  hotel Wi-Fi never sees Tailscale traffic. The trade-off: peers behind NAT relay through DERP instead
  of connecting directly. Peers with a public endpoint still connect directly.
- Using a Tailscale **exit node** or **subnet routes** sends that traffic through Tailscale instead
  of Mullvad, because that's what you asked Tailscale to do.
- `/etc/pf.conf` is **never modified**, so Docker, OrbStack, UTM and Internet Sharing keep working.
- The services run from a root-owned copy in `/usr/local/share/mullscale`, so a user-level process
  can't tamper with code that runs as root.

See [SECURITY.md](SECURITY.md) for details.

### Measured behavior (Mullvad 2026.6, Tailscale 1.106, macOS 27)

| Event | Tailnet outage (measured, 0.5 s pings) |
|---|---|
| Mullvad disconnect | 2.5 s (it heals itself) |
| Mullvad connect | 6.5 s (it heals itself) |
| Mullvad relay switch | 11.5 s (it heals itself) |
| Tailscale started before Mullvad (boot race) | ~20-35 s after Mullvad connects (the watcher relaunches Tailscale) |
| Reboot with lockdown on | ~45 s after the watcher starts (it relaunches Tailscale) |

## Linux

Works with systemd and OpenRC. You need the Mullvad app, Tailscale, bash, `nft` (nftables) and `ip` (iproute2).
The install command and the CLI are the same as on macOS.

Without mullscale, Mullvad's routing rule sends tailnet packets into its tunnel and its kill switch blocks Tailscale.
mullscale adds one nftables table and one routing rule that let tailnet traffic past, and only through `tailscale0`.
[SECURITY.md](SECURITY.md#linux) describes them.

The rules stay in place while Mullvad and Tailscale connect, disconnect and restart, so there is no background
process: the `mullscale` service (`/etc/systemd/system/mullscale.service` or `/etc/init.d/mullscale`) loads them once
at boot. If something else clears them (`nft flush ruleset`), run `mullscale fix`.
A full flush also clears Mullvad's and Tailscale's own firewall rules, which mullscale can't restore: reconnect
Mullvad and restart Tailscale before running it.

As on macOS, the installer turns off Mullvad's DNS content blockers. Their servers are at `100.64.0.x`, and Tailscale
drops their answers, so no website would load by name while Mullvad is connected. It prints the command that turns
them back on if you uninstall. It leaves your other Mullvad settings alone.

Limits:
- MagicDNS names resolve while Mullvad is connected only with systemd-resolved. Without it, as on most OpenRC
  systems, both apps want `/etc/resolv.conf`; use tailnet IPs.
- Subnet routes and exit nodes don't work while Mullvad is connected; that traffic stays in Mullvad. The same goes
  for containers that reach the tailnet through this machine.
- DNS queries sent directly to a tailnet device at `100.64.0.0`-`100.64.0.63` don't reach it while Mullvad is
  connected: Mullvad's DNS content blockers use those addresses.
- Tailscale's interface must have its default name, `tailscale0`.

### Gentoo

Mullvad is in the [GURU](https://wiki.gentoo.org/wiki/Project:GURU) overlay:

```bash
emerge --ask net-vpn/mullvadvpn-app net-vpn/tailscale net-firewall/nftables sys-apps/iproute2
rc-update add mullvad-daemon default && rc-update add tailscale default   # OpenRC
```

Then run the install command above. With your own kernel config, also enable `CONFIG_NFT_FIB_INET`,
`CONFIG_NFT_CT`, `CONFIG_NFT_MASQ`, `CONFIG_IP_MULTIPLE_TABLES` and, with IPv6, `CONFIG_IPV6_MULTIPLE_TABLES`.

## Don'ts

- Don't turn on Mullvad's DNS content blockers. Filter DNS through Tailscale (e.g. NextDNS) instead.
- Don't use a Tailscale exit node and Mullvad for internet traffic at the same time. Pick one.
- Don't run Homebrew's `tailscaled` and the Tailscale app together.

**Alternative:** if you don't need the Mullvad app itself, Tailscale's
[Mullvad exit nodes add-on](https://tailscale.com/kb/1258/mullvad-exit-nodes) gives you a single VPN
with no conflicts at all.

## What gets installed

| Path | Purpose |
|---|---|
| `/usr/local/share/mullscale/` | root-owned copy of the tool |
| `/usr/local/bin/mullscale` | the CLI |
| `/Library/LaunchDaemons/io.github.wiztek-llc.mullscale.pfguard.plist` | firewall guard (root) |
| `~/Library/LaunchAgents/io.github.wiztek-llc.mullscale.watch.plist` | Tailscale watcher (you) |
| `/usr/local/etc/mullscale.conf` | your tailnet domain |
| `/etc/resolver/<tailnet-domain>` | MagicDNS resolver |
| `/usr/local/bin/tailscale` | CLI wrapper (only if none exists) |
| `/var/log/mullscale.log`, `~/Library/Logs/mullscale.log` | logs |

`mullscale uninstall` removes all of it. Your Mullvad and Tailscale settings are left alone.

## Development

```bash
bash test/run.sh                       # unit tests (no root, no network)
MULLSCALE_TEST_PF=1 bash test/run.sh   # also load the anchor into real pf (needs sudo)
bash test/linux.sh                     # Linux firewall and routing tests (no root)
shellcheck -x -s bash bin/mullscale libexec/* lib/*.sh linux/mullscale.initd install.sh test/*.sh
./bin/mullscale install                # install from your checkout
```

Bug reports are welcome. Please include `mullscale` output, `mullscale logs` (macOS), and your OS, Mullvad
and Tailscale versions, with tailnet names and IPs redacted.

## Credits

Built on findings from [RKursatV/tailscale-mullvad-macos](https://github.com/RKursatV/tailscale-mullvad-macos)
(the pf anchor ordering and the boot-race diagnosis) and
[tobomobo/mullvad-tailscale-macos](https://github.com/tobomobo/mullvad-tailscale-macos) (pinning the
exception to the interface), plus Mullvad's own `talpid-core` firewall source.
Not affiliated with Mullvad VPN AB or Tailscale Inc.

## License

MIT
