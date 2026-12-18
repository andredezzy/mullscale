#!/bin/bash
# Unit tests: pure parsing/rendering logic against fixtures. No root, no network.
# With MULLSCALE_TEST_PF=1 (CI, passwordless sudo) it also loads the rendered
# anchor into a real pf and reads it back.
set -u
cd "$(dirname "$0")/.." || exit 1
. lib/common.sh
F=test/fixtures
pass=0; fail=0
eq() {  # name expected actual
  if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "ok   $1"
  else fail=$((fail + 1)); echo "FAIL $1"; echo "     expected: [$2]"; echo "     actual:   [$3]"; fi
}

eq "ifaces: standalone app, Mullvad + Obscura + OrbStack present" "utun16" "$(tailscale_ifaces_from < $F/ifconfig-mullvad-connected.txt)"
eq "ifaces: none when Tailscale is down" "" "$(tailscale_ifaces_from < $F/ifconfig-no-tailscale.txt)"
eq "ifaces: IPv6-only Tailscale still detected" "utun4" "$(tailscale_ifaces_from < $F/ifconfig-v6-only.txt)"
eq "ifaces: CGNAT edge (100.128.x is NOT Tailscale)" "" "$(printf 'utun9: flags=8051<UP>\n\tinet 100.128.0.1 --> 100.128.0.1 netmask 0xffffffff\n' | tailscale_ifaces_from)"
eq "ifaces: en0 with a 100.64 ISP CGNAT address is ignored" "" "$(printf 'en0: flags=8863<UP>\n\tinet 100.70.1.2 netmask 0xffc00000\n' | tailscale_ifaces_from)"

eq "rules: render" "$(cat $F/rules-utun16.txt)" "$(render_rules utun16)"

eq "mullvad sig: connected" "connected utun17" "$(mullvad_sig_from_json < $F/mullvad-connected.json)"
eq "mullvad sig: disconnected" "disconnected -" "$(mullvad_sig_from_json < $F/mullvad-disconnected.json)"
eq "mullvad sig: garbage" "unknown -" "$(echo 'not json' | mullvad_sig_from_json)"

eq "ts info: online peers, direct first" "Running 100.64.0.20 100.64.0.30" "$(ts_info_from_json < $F/tailscale-status.json)"
eq "ts info: garbage" "unknown" "$(echo 'nope' | ts_info_from_json)"
eq "ts info: LAN peers are probed last" "Running 100.64.0.23 100.64.0.24 100.64.0.21" "$(ts_info_from_json < $F/tailscale-status-lan.json)"
eq "ts info: node key but no control server is Stuck" "Stuck" "$(ts_info_from_json < $F/tailscale-status-stuck.json)"
eq "ts info: NoState without a node key is not Stuck" "NoState" "$(ts_info_from_json < $F/tailscale-status-starting-fresh.json)"
eq "ts info: Running but offline with no peers is Stuck (after boot)" "Stuck" "$(ts_info_from_json < $F/tailscale-status-running-no-control.json)"
eq "ts info: Running and offline with peers is left to the pings" "Running 100.64.0.9" \
  "$(echo '{"BackendState":"Running","HaveNodeKey":true,"Self":{"Online":false},"Peer":{"k":{"HostName":"x","Online":true,"TailscaleIPs":["100.64.0.9"],"CurAddr":""}}}' | ts_info_from_json)"
eq "ts info: Running with no peers but online is not Stuck" "Running" \
  "$(echo '{"BackendState":"Running","HaveNodeKey":true,"Self":{"Online":true},"Peer":null}' | ts_info_from_json)"
eq "ts summary: shows an internet peer, not a LAN one" "100.64.0.10 example.ts.net 100.64.0.23 zz-vps.example.ts.net" "$(ts_summary_from_json < $F/tailscale-status-lan.json)"

for a in 192.168.15.8:41641 10.0.0.2:1 172.16.0.1:1 172.31.255.1:1 169.254.1.1:1 "[fe80::1%en0]:41641" "[FD7A:115C::1]:1" "[fc00::1]:1"; do
  eq "lan endpoint: $a" 0 "$(is_lan_endpoint "$a"; echo $?)"
done
for a in 169.150.198.72:56329 172.32.0.1:1 100.64.0.1:1 "[2804:7f0::b714]:41641" "[2001:db8::1]:41641"; do
  eq "internet endpoint: $a" 1 "$(is_lan_endpoint "$a"; echo $?)"
done

eq "ping: pong over the internet" ok "$(echo 'pong from ae (100.68.52.65) via 169.150.198.72:56329 in 14ms' | ping_result_from)"
eq "ping: pong over DERP" ok "$(printf 'pong from ae (100.68.52.65) via DERP(sao) in 30ms\n' | ping_result_from)"
eq "ping: pong over the LAN only" lan "$(echo 'pong from m2 (100.68.233.102) via 192.168.15.8:41641 in 9ms' | ping_result_from)"
eq "ping: pong over a global IPv6 on the same LAN" ok "$(echo 'pong from m2 (100.68.233.102) via [2804:7f0::b714]:41641 in 9ms' | ping_result_from)"
eq "ping: explicit failure" noreply "$(printf 'ping "100.68.52.65" timed out\n2026/12/18 15:42:00 no reply\n' | ping_result_from)"
eq "ping: inconclusive output" "" "$(echo 'some CLI error' | ping_result_from)"
eq "ts summary" "100.64.0.10 example.ts.net 100.64.0.20 alpha.example.ts.net" "$(ts_summary_from_json < $F/tailscale-status.json)"
eq "BackendState via plutil" "Running" "$(json_get BackendState < $F/tailscale-status.json)"

for d in tail1234.ts.net example.ts.net corp.example.com; do eq "domain ok: $d" 0 "$(valid_domain "$d"; echo $?)"; done
for d in "" "../etc" "a b.ts.net" "x;rm -rf /.ts.net" "-bad.ts.net" "nodot"; do eq "domain rejected: '$d'" 1 "$(valid_domain "$d"; echo $?)"; done

if [ "${MULLSCALE_TEST_PF:-0}" = 1 ]; then
  render_rules utun99 > /tmp/mullscale-test.rules
  sudo /sbin/pfctl -a com.apple/mullscale-test -f /tmp/mullscale-test.rules 2>/dev/null
  eq "pf: anchor loads and reads back" "pass quick on utun99 all no state" "$(sudo /sbin/pfctl -a com.apple/mullscale-test -sr 2>/dev/null)"
  eq "pf: nat exemption loads" "no nat on utun99 all" "$(sudo /sbin/pfctl -a com.apple/mullscale-test -sn 2>/dev/null)"
  sudo /sbin/pfctl -a com.apple/mullscale-test -F all >/dev/null 2>&1
fi

echo; echo "$pass passed, $fail failed"
[ $fail -eq 0 ]
