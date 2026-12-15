#!/bin/bash
# Linux tests: load the real exception next to Mullvad's and Tailscale's rules in
# network namespaces and watch where packets go. Nothing outside them is touched.
#   usage: test/linux.sh        (re-runs itself in an unprivileged user namespace)
set -u
cd "$(dirname "$0")/.." || exit 1
if [ -z "${MULLSCALE_TEST_NS:-}" ]; then MULLSCALE_TEST_NS=1 exec unshare -rnm /bin/bash "$0"; fi
# The copy is for CI: root inside a user namespace cannot look up absolute paths in another user's home.
mount -t tmpfs tmpfs /run && mkdir /run/netns && cp -R bin lib libexec /run || exit 1
F=test/fixtures
TS_MARK=524288  # 0x80000; ping only takes decimal
TS4=100.100.0.1; TS6=fd7a:115c:a1e0::1; PEER4=100.100.0.2; PEER6=fd7a:115c:a1e0::2; WEB=198.51.100.7; WEB2=198.51.100.8
pass=0; fail=0
t() {  # name expected-exit command...
  local name=$1 want=$2 got out; shift 2; out="$("$@" 2>&1)"; got=$?; [ $got = 0 ] || got=1
  if [ $got = "$want" ]; then pass=$((pass + 1)); echo "ok   $name"
  else fail=$((fail + 1)); echo "FAIL $name"; echo "$out"; fi
}

# link <namespace> <interface> <our address> <our IPv6 address>: the namespace answers for every
# address the tests use, so a packet that takes the wrong exit is seen there instead of vanishing.
# One MAC address on both ends and no ARP make the pair point-to-point, like a tunnel.
link() {
  local mac=02:00:00:00:00:01 a
  ip netns add "$1"
  ip link add "$2" address $mac arp off type veth peer name far address $mac arp off netns "$1"
  ip addr add "$3" dev "$2"; ip addr add "$4" dev "$2" nodad; ip link set "$2" up
  ip -n "$1" link set lo up; ip -n "$1" link set far up
  for a in $PEER4 $WEB 100.64.0.3 100.100.100.100; do ip -n "$1" addr add "$a/32" dev lo; done
  ip -n "$1" addr add $PEER6/128 dev lo nodad
  [ "$1" = tailnet ] || ip -n "$1" addr add $WEB2/32 dev lo
  ip -n "$1" route add default dev far; ip -n "$1" -6 route add default dev far
  ip netns exec "$1" nft "add table inet seen; add chain inet seen in { type filter hook prerouting priority 0; }"
}
watch_for() { local ns; for ns in tailnet relay wifi; do ip netns exec $ns nft "flush chain inet seen in; add rule inet seen in $1 counter"; done; }
seen() { ip netns exec "$1" nft list chain inet seen in | grep -q 'packets [1-9]'; }
# went_only <namespace> <nft match> <command...>: the command's packets reach that namespace and no other
went_only() {
  local want=$1 ns; watch_for "$2"; shift 2; "$@" >/dev/null 2>&1
  for ns in tailnet relay wifi; do if [ $ns = "$want" ]; then seen $ns || return 1; else seen $ns && return 1; fi; done; return 0
}
ping1() { ping -c 1 -W 1 "$@"; }
dns() { echo x > "/dev/udp/$1/53"; sleep 0.1; }
# Nothing listens on port 53 there, so an answer is an ICMP error, which makes the second write fail.
dns_answered() { ! { echo x >&3 && sleep 0.2 && echo x >&3; } 3<>"/dev/udp/$1/53"; }
from_tailnet() { ip netns exec tailnet ping -c 1 -W 1 -I "$1" "$2"; }

tailscale_up() {
  ip route add $PEER4/32 dev tailscale0 table 52; ip route add 100.100.100.100/32 dev tailscale0 table 52
  ip -6 route add $PEER6/128 dev tailscale0 table 52
  local f; for f in -4 -6; do
    ip $f rule add pref 5210 fwmark $TS_MARK/0xff0000 lookup main
    ip $f rule add pref 5250 fwmark $TS_MARK/0xff0000 unreachable
    ip $f rule add pref 5270 lookup 52
  done
  nft -f - < $F/linux-tailscale.nft && nft list table inet tailscale >/dev/null || exit 1
}
tailscale_down() {
  local f p; ip route flush table 52; ip -6 route flush table 52; nft delete table inet tailscale
  for f in -4 -6; do for p in 5210 5250 5270; do ip $f rule del pref $p; done; done
}
# Without a pref the kernel puts a new rule first, as it does for Mullvad.
mullvad_up() {
  local f; for f in -4 -6; do
    ip $f route add default dev wg0-mullvad table 1836018789
    ip $f rule add not fwmark 0x6d6f6c65 lookup 1836018789
    ip $f rule add lookup main suppress_prefixlength 0
  done
  nft -f - < $F/linux-mullvad.nft && nft list table inet mullvad >/dev/null || exit 1
}
mullvad_down() {
  local f; for f in -4 -6; do
    ip $f route flush table 1836018789
    ip $f rule del not fwmark 0x6d6f6c65 lookup 1836018789; ip $f rule del lookup main suppress_prefixlength 0
  done
  nft delete table inet mullvad
}
rules() { /bin/bash /run/libexec/linux-root "$1"; }

ip link set lo up
sysctl -qw net.ipv4.conf.all.src_valid_mark=1 net.ipv4.ip_forward=1
link tailnet tailscale0 $TS4/32 $TS6/128
link relay wg0-mullvad 10.64.9.9/32 fc00::9/128
link wifi wlan0 192.0.2.9/24 2001:db8::9/64
ip route add default dev wlan0; ip -6 route add default dev wlan0

echo "# the problem, without mullscale"
tailscale_up; mullvad_up
t "tailnet traffic is swallowed by Mullvad" 0 went_only relay "ip daddr $PEER4" ping1 $PEER4
t "peers cannot reach this machine" 1 from_tailnet $PEER4 $TS4
mullvad_down; tailscale_down; mullvad_up; tailscale_up
t "tailscaled is blocked when Mullvad connected first" 1 ping1 -m $TS_MARK $WEB
t "while other traffic works" 0 ping1 $WEB
mullvad_down

checks() {
  t "reach a peer over IPv4" 0 went_only tailnet "ip saddr $TS4 ip daddr $PEER4" ping1 $PEER4
  t "reach a peer over IPv6" 0 went_only tailnet "ip6 saddr $TS6 ip6 daddr $PEER6" ping1 $PEER6
  t "a peer's reply arrives" 0 ping1 $PEER4
  t "a peer's IPv6 reply arrives" 0 ping1 $PEER6
  t "a peer reaches this machine" 0 from_tailnet $PEER4 $TS4
  t "a peer reaches this machine over IPv6" 0 from_tailnet $PEER6 $TS6
  t "MagicDNS queries go to Tailscale" 0 went_only tailnet "udp dport 53" dns 100.100.100.100
}
tunnelled() {
  t "other traffic stays in Mullvad" 0 went_only relay "ip daddr $WEB" ping1 $WEB
  t "tailscaled's own traffic goes through Mullvad" 0 went_only relay "ip daddr $WEB" ping1 -m $TS_MARK $WEB
  t "Mullvad's content-blocking DNS stays in Mullvad" 0 went_only relay "udp dport 53" dns 100.64.0.3
  t "but Tailscale drops the answers, so install turns it off" 1 dns_answered 100.64.0.3
  t "tailnet clients using this machine as a router stay in Mullvad" 0 went_only relay "ip daddr $WEB2" from_tailnet $PEER4 $WEB2
}

echo "# Mullvad disconnected"
t "rules load" 0 rules up
t "rules load twice" 0 rules up
failed_reload() {
  # shellcheck disable=SC2329  # linux-root calls it
  nft() { [ "$1" != -f ] && command nft "$@"; }; export -f nft
  rules up; unset -f nft; nft list table inet mullscale
}
t "a failed reload keeps the loaded firewall table" 0 failed_reload
checks
t "other traffic is untouched" 0 went_only wifi "ip daddr $WEB" ping1 $WEB
echo "# Mullvad connects after mullscale"
mullvad_up; checks; tunnelled
echo "# Mullvad reconnects"
mullvad_down; mullvad_up; checks; tunnelled
echo "# Mullvad was connected before mullscale and Tailscale"
mullvad_down; tailscale_down; rules down; mullvad_up; rules up; tailscale_up; checks; tunnelled

echo "# Tailscale goes away"
tailscale_down
nowhere() { watch_for "ip daddr $PEER4"; ping1 $PEER4; seen wifi || seen relay; }
t "tailnet traffic never leaves by another interface" 1 nowhere
nowhere6() { watch_for "ip6 daddr $PEER6"; ping1 $PEER6; seen wifi || seen relay; }
t "tailnet IPv6 traffic never leaves by another interface" 1 nowhere6
t "Mullvad's content-blocking DNS answers again" 0 dns_answered 100.64.0.3
mullvad_down
nowhere_dns() { watch_for "udp dport 53"; dns 100.64.0.3; seen wifi || seen relay; }
t "nor do DNS queries to a tailnet device at one of Mullvad's DNS addresses" 1 nowhere_dns
mullvad_up; tailscale_up

echo "# status"
mkdir /run/stubs
stub() { printf '#!/bin/bash\n%s\n' "$2" > "/run/stubs/$1"; chmod 755 "/run/stubs/$1"; }
stub id 'echo 1000'
stub mullvad 'echo Connected'
stub tailscale "case \$1 in ip) echo $TS4 ;; esac"
stub curl 'echo "You are connected to Mullvad (server test)."'
sudo_cached() { stub sudo 'shift; exec "$@"'; }
sudo_locked() { stub sudo 'exit 1'; }
# status_says <text> <exit>
status_says() { local out rc; out="$(PATH="/run/stubs:$PATH" /bin/bash /run/bin/mullscale status)"; rc=$?; echo "$out"; [ $rc = "$2" ] && grep -q "$1" <<<"$out"; }
sudo_cached
t "status reads the firewall through a cached sudo login" 0 status_says "firewall table loaded" 0
ip -6 rule del pref 5209
t "status detects a missing IPv6 rule" 0 status_says "routing rule missing" 1
ip -4 rule del pref 5209
ip -4 rule add pref 5209 lookup main
ip -6 rule add pref 5209 fwmark 0x80000/0xff0000 lookup 1836018789
t "status rejects an unrelated IPv4 rule at the same priority" 0 status_says "routing rule missing" 1
ip -4 rule del pref 5209 lookup main
rules up
sudo_locked
t "status does not call an unchecked firewall good" 0 status_says "No problems found, but the firewall table was not checked." 0
stub mullvad "case \$1 in dns) echo 'Block ads: true' ;; *) echo Connected ;; esac"
t "status reports Mullvad's content-blocking DNS" 0 status_says "content blockers are on" 1
stub mullvad 'echo Connected'
sudo_cached; nft delete table inet mullscale
t "status reports a missing firewall table" 0 status_says "firewall table missing" 1

echo "# uninstall"
rules up
rules down
t "the firewall table is gone" 1 nft list table inet mullscale
t "the routing rules are gone" 1 grep -q 5209: <(ip rule; ip -6 rule)
no_ipv6_rules() {
  # shellcheck disable=SC2329  # linux-root calls it
  ip() { [ "$1 $2 $3" != "-6 rule add" ] && command ip "$@"; }; export -f ip
  ! rules up; local failed=$?; unset -f ip
  [ $failed = 0 ] && nft list table inet mullscale && ! grep 5209: <(ip rule; ip -6 rule)
}
t "a load that fails for lack of IPv6 routing rules keeps the firewall table and no routing rule" 0 no_ipv6_rules

# shellcheck source=../lib/common.sh
. lib/common.sh
t "status: first online peer, not ourselves, whatever its name" 0 [ "$(ts_peer_from_status 100.64.0.10 < $F/linux-tailscale-status.txt)" = "100.64.0.20 offline-site-nas" ]

echo; echo "$pass passed, $fail failed"
[ $fail -eq 0 ]
