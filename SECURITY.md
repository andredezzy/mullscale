# Security model

mullscale punches exactly one hole in Mullvad's kill switch: **traffic on Tailscale's own utun
interface**. This file explains what that does and doesn't allow.

## What is allowed

```
no nat on utunN all
pass quick on utunN all no state
```

The rules are loaded into the pf anchor `com.apple/mullscale`, where `utunN` is the interface that
carries this Mac's Tailscale address (`100.64.0.0/10` or `fd7a:115c:a1e0::/48`). Packets only reach
that interface if the routing table sends them there, which means tailnet addresses, plus any subnet
routes or exit node *you* enabled in Tailscale. Everything that goes into it is encrypted by
Tailscale's WireGuard.

## What is NOT allowed

- Traffic on Wi-Fi/Ethernet. Mullvad's rules still apply, so the exception can't be abused by a
  network that hands you `100.64.x.x` addresses. Detection requires a `utun` interface, and the
  test suite covers this case.
- DNS to anything except Mullvad's resolver, or `100.100.100.100` for your tailnet domain only.
- Tailscale's own transport outside Mullvad. Control, DERP and peer UDP all ride inside the Mullvad
  tunnel, the same as any other app.

## Linux

The exception is a separate nftables table, `inet mullscale`, plus one routing rule:

- Packets from this machine to `100.64.0.0/10` and `fd7a:115c:a1e0::/48`, and packets arriving on `tailscale0` for
  this machine, get Mullvad's split-tunnel marks. Marked packets to those ranges are dropped unless they leave
  through `tailscale0`, so they can't reach Wi-Fi or Ethernet, even when Tailscale is down.
- DNS to `100.64.0.0/26`, where Mullvad's content-blocking resolvers are, is not marked when its route goes into
  Mullvad's tunnel, and stays there. While Mullvad is disconnected it is treated like any other tailnet traffic, so it
  leaves through `tailscale0` or not at all.
- Packets that tailnet devices route through this machine are not marked. They stay subject to Mullvad's rules.
- Packets carrying Tailscale's own mark look up Mullvad's routing table first, so Tailscale's transport goes
  through the tunnel. Setting that mark needs root.

No process keeps running. Everything below about the root daemon and the grace period is macOS only.

## Trade-offs to know about

- **Exit nodes / subnet routes:** if you enable a Tailscale exit node, internet traffic leaves via
  that node rather than Mullvad. Mullvad's app will still show "connected".
- **Stateless rules:** Mullvad flushes pf states on every reconnect, so the rules are `no state`.
  That makes them symmetric (in and out) on the Tailscale interface. Inbound tailnet connections are
  governed by your Tailscale ACLs.
- **Root daemon:** the firewall guard runs as root from a root-owned directory. It only reads
  `ifconfig`/`scutil` output, writes one pf anchor, one resolver file, and its own state files. It
  writes a tailnet domain into `/etc/resolver` only if it passes a strict hostname check.
- **Grace period:** when Tailscale's interface briefly loses its addresses (on every network change),
  the rules stay for 120 s. They match nothing in that window.

## Reporting

Please report security issues privately via GitHub's "Report a vulnerability" (Security tab) rather
than a public issue.
