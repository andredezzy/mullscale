# Changelog

## Unreleased
- Fix: the watcher never repaired Tailscale when it started before Mullvad with lockdown on. Tailscale then sits in `NoState`, unable to reach its control server, and the watcher treated that as "still starting" forever. A node that has a key but stays in `NoState`/`Starting` while Mullvad is connected now counts as stuck. Measured on macOS 27 with Mullvad 2026.6: healed 35 s after Mullvad connected; before, never.
- Fix: after a reboot with lockdown on, Tailscale can report `Running` while offline with no peers at all, because it never reached its control server. The watcher had no peer to ping and, since Mullvad was already connected when the watcher started at login, never checked. That state now counts as stuck too, and the watcher checks once 20 s after it starts. Measured over real reboots: before, the tailnet was still dead 4 min after login; with this check alone it was back 67 s after login.
- Faster repair: for 60 s after the watcher starts and after Mullvad connects, the watcher checks every loop (~3 s) for a stuck Tailscale and relaunches it once it has been stuck for 10 s, instead of waiting for the settle and confirm delays. Measured: back ~41 s after login on a real reboot (was 67 s), and 22 s after a Mullvad reconnect (was 39 s). No relaunch in a 70 s healthy run.
- Fix: a peer that answered over the LAN made the watcher think Tailscale was healthy. Mullvad's "Local network sharing" lets LAN traffic through even when Tailscale is stuck on the firewalled interface. LAN answers (private IPv4, link-local, ULA) no longer count as proof of health, and peers reached over the internet are probed first. `mullscale status` tests against such a peer too.
- Linux support, with systemd or OpenRC (including Gentoo). An nftables table and a routing rule, loaded at boot; no background process. As on macOS, the installer turns off Mullvad's DNS content blockers.

## 1.0.1
Fix: the watcher could relaunch Tailscale over and over on a heavily loaded Mac.
- A slow or timed-out `mullvad status` is no longer treated as a Mullvad reconnect.
- Slow or timed-out Tailscale CLI calls count as "indeterminate", not "broken". The watcher only acts on explicit ping failures to every online peer.
- A failure is confirmed with a second check (15 s later) after a Mullvad change, or 3 checks in a row during periodic checks.
- Auto-repair pauses while the 5-min load average is above 3x the core count. `mullscale status` warns about this.
- After a relaunch that doesn't help, the cooldown doubles each time (capped at 30 min). There's also a hard cap of 3 relaunches per hour.

## 1.0.0
First public release.
- Firewall guard: pf exception pinned to Tailscale's utun, ordered before Mullvad's kill switch, self-healing every 2 s, 120 s grace through network changes.
- Tailscale watcher: detects the "Running but dead" state after Mullvad connects (boot race) and relaunches Tailscale.
- MagicDNS resolver for the tailnet domain, detected automatically.
- Turns off Mullvad DNS content blockers (they collide with 100.64.0.0/10).
- Wrapper for the `tailscale` CLI that always matches the app.
- `mullscale status` health check with live end-to-end tests; `fix`, `install`, `uninstall`, `logs`.
- No dependencies beyond macOS built-ins.
