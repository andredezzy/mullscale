# shellcheck shell=bash
# Linux versions of the mullscale commands. Sourced by bin/mullscale.

[ "${1:-}" != logs ] || die "mullscale keeps no log on Linux. With systemd, try: journalctl -u mullscale"

linux_root() {
  if [ "$(id -u)" = 0 ]; then "$@"
  elif command -v sudo >/dev/null; then sudo "$@"
  elif command -v doas >/dev/null; then doas "$@"
  else die "this needs root: re-run as root"; fi
}

preflight() {
  [ -n "$(mullvad_cli)" ] || die "Mullvad VPN app not found. Install it from https://mullvad.net/download"
  [ -n "$(ts_cli)" ] || die "Tailscale not found. Install it from https://tailscale.com/download/linux"
  linux_root /bin/sh -c 'command -v nft && command -v ip' >/dev/null || die "nft and ip are required. Install nftables and iproute2."
  uses_systemd || command -v rc-service >/dev/null || die "systemd or OpenRC is required."
}

transport_rules_loaded() {
  transport_rule -4 show | grep -q . || return 1
  [ ! -e /proc/net/if_inet6 ] || transport_rule -6 show | grep -q .
}

cmd_status() {
  local TS msig ts_ip="" peer peer_name as=() verdict=""
  TS="$(ts_cli)"
  msig="$(to 5 "$(mullvad_cli)" status 2>/dev/null | head -1)"
  echo "${B}Apps${N}"
  check_mullvad "$msig"
  if to 5 "$TS" status --peers=false >/dev/null 2>&1; then
    ts_ip="$(to 5 "$TS" ip -4 2>/dev/null)"; ok "Tailscale: running (${ts_ip:-?})"
  else bad "Tailscale: not running"; fi

  echo "${B}Settings${N}"
  check_blockers

  echo "${B}Services${N}"
  # Only root can read the firewall, and status must not ask for a password.
  [ "$(id -u)" = 0 ] || as=(sudo -n)
  if ! "${as[@]}" true 2>/dev/null; then
    warn "firewall table not checked (needs root: sudo mullscale)"
    verdict="No problems found, but the firewall table was not checked."
  elif "${as[@]}" nft list table inet mullscale >/dev/null 2>&1; then ok "firewall table loaded"
  else bad "firewall table missing (run: mullscale fix)"; fi
  if transport_rules_loaded 2>/dev/null; then ok "routing rule loaded"; else bad "routing rule missing (run: mullscale fix)"; fi

  echo "${B}Live tests${N}"
  read -r peer peer_name <<<"$(to 8 "$TS" status 2>/dev/null | ts_peer_from_status "$ts_ip")"
  if [ -z "$peer" ]; then warn "no online peer to test against"
  else
    if to 8 "$TS" ping -c 1 --timeout 5s "$peer" 2>/dev/null | grep -q '^pong'; then ok "Tailscale transport → $peer_name"
    else bad "Tailscale transport → $peer_name"; fi
    if ping -c 2 -W 2 -q "$peer" 2>/dev/null | grep -qE ' [12] received'; then ok "system traffic → $peer"
    else warn "no ping reply from $peer (its firewall, or ours? try: mullscale fix)"; fi
    if to 5 getent hosts "$peer_name" >/dev/null; then ok "MagicDNS $peer_name"
    else warn "MagicDNS $peer_name does not resolve (it needs systemd-resolved while Mullvad is connected)"; fi
  fi
  finish_status "$msig" "$verdict"
}

# Tailscale's firewall drops packets from 100.64.0.0/10 that arrive outside its own interface,
# and the answers from Mullvad's content-blocking DNS servers (100.64.0.x) are such packets.
turn_off_blockers() {
  local MV flags; MV="$(mullvad_cli)"
  flags="$(to 5 "$MV" dns get 2>/dev/null | sed -n 's/^Block \(.*\): true$/--block-\1/p' | tr ' \n' '- ')"
  [ -n "$flags" ] || return 0
  "$MV" dns set default >/dev/null || die "could not turn off Mullvad's DNS content blockers"
  echo "✓ Mullvad DNS content blockers turned off: Tailscale blocks their answers, so no website would load."
  echo "  To turn them back on after uninstalling: mullvad dns set default $flags"
}

cmd_install() {
  preflight
  echo "${B}Installing mullscale $MULLSCALE_VERSION${N}"
  linux_root /bin/bash "$SRC/libexec/linux-root" install || die "install failed"
  turn_off_blockers
  echo; cmd_status
}

cmd_uninstall() { linux_root /bin/bash "$SRC/libexec/linux-root" uninstall; }

cmd_fix() {
  linux_root /bin/bash "$SHARE/libexec/linux-root" up || die "reload failed (run: mullscale install)"
  cmd_status
}
