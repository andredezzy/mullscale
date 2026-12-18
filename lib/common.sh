# shellcheck shell=bash disable=SC2034  # constants are used by the scripts that source this
# Shared helpers for mullscale. Sourced by bin/mullscale and libexec/*.
# Only macOS built-ins are used (no python3: on a fresh Mac it triggers the
# "install developer tools" dialog).

MULLSCALE_VERSION="1.0.1"
PREFIX="${MULLSCALE_PREFIX:-/usr/local}"
SHARE="$PREFIX/share/mullscale"
CONF="$PREFIX/etc/mullscale.conf"
ANCHOR="com.apple/mullscale"
LABEL_DAEMON="io.github.wiztek-llc.mullscale.pfguard"
LABEL_AGENT="io.github.wiztek-llc.mullscale.watch"
DAEMON_LOG="/var/log/mullscale.log"
STATE_IFACES="/var/run/mullscale.ifaces"
TS_APP="/Applications/Tailscale.app"
TS_ULA_PREFIX="fd7a:115c:a1e0:"

# run with a timeout (macOS has no timeout(1)); degrade gracefully without perl
to() {
  local t=$1; shift
  if [ -x /usr/bin/perl ]; then /usr/bin/perl -e 'alarm shift; exec @ARGV' "$t" "$@"; else "$@"; fi
}

# Tailscale CLI: prefer the app's bundled binary (always matches the running
# extension; symlinking it crashes, so callers exec it by full path).
ts_cli() {
  local c
  for c in "$TS_APP/Contents/MacOS/Tailscale" "$(command -v tailscale 2>/dev/null)" \
           /opt/homebrew/bin/tailscale /usr/local/bin/tailscale; do
    [ -n "$c" ] && [ -x "$c" ] && { echo "$c"; return 0; }
  done
  return 1
}

mullvad_cli() {
  local c
  for c in /usr/local/bin/mullvad "/Applications/Mullvad VPN.app/Contents/Resources/mullvad" \
           "$(command -v mullvad 2>/dev/null)"; do
    [ -n "$c" ] && [ -x "$c" ] && { echo "$c"; return 0; }
  done
  return 1
}

# json_get <key.path> : read JSON on stdin, print a scalar (empty if missing)
json_get() { /usr/bin/plutil -extract "$1" raw -o - - 2>/dev/null; }

# js_json <body> : run a JavaScript function body with `j` = parsed stdin JSON.
# Used only for rare, structured reads (peer lists), never in tight loops.
js_json() {
  /usr/bin/osascript -l JavaScript -e '
ObjC.import("Foundation");
function run(argv) {
  const d = $.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile;
  let j = {};
  try { j = JSON.parse($.NSString.alloc.initWithDataEncoding(d, 4).js); } catch (e) {}
  return (new Function("j", argv[0]))(j);
}' "$1" 2>/dev/null
}

# Print the utun interface(s) carrying a Tailscale address, space-separated.
# Reads `ifconfig` output on stdin (testable with fixtures).
tailscale_ifaces_from() {
  /usr/bin/awk -v ula="$TS_ULA_PREFIX" '
    /^[a-z]/ { ifc = $1; sub(":$", "", ifc); next }
    ifc ~ /^utun[0-9]+$/ && $1 == "inet" {
      split($2, o, "."); if (o[1] == 100 && o[2] >= 64 && o[2] <= 127) hit[ifc] = 1
    }
    ifc ~ /^utun[0-9]+$/ && $1 == "inet6" && index(tolower($2), ula) == 1 { hit[ifc] = 1 }
    END { for (i in hit) print i }' | /usr/bin/sort -V | /usr/bin/tr '\n' ' ' | /usr/bin/sed 's/ $//'
}
tailscale_ifaces() { /sbin/ifconfig 2>/dev/null | tailscale_ifaces_from; }

# Render the pf anchor for the given interfaces.
render_rules() {
  local i
  echo "# managed by mullscale - do not edit"
  for i in "$@"; do echo "no nat on $i all"; done
  for i in "$@"; do echo "pass quick on $i all no state"; done
}

# "<state> <tunnel-iface|->" from `mullvad status --json` on stdin
mullvad_sig_from_json() {
  local j s i; j="$(cat)"
  s="$(printf '%s' "$j" | json_get state)"; i="$(printf '%s' "$j" | json_get details.endpoint.tunnel_interface)"
  echo "${s:-unknown} ${i:--}"
}

# Addresses Mullvad's "Local network sharing" lets through outside the tunnel:
# private IPv4, link-local and ULA IPv6. A peer reached at one of these still
# answers when Tailscale is stuck on the physical interface, so its answer
# proves nothing about Tailscale's internet transport.
LAN_ADDR_RE='^(10\.|192\.168\.|169\.254\.|172\.(1[6-9]|2[0-9]|3[01])\.|fe[89ab][0-9a-f]:|f[cd][0-9a-f]{2}:)'

# "ip:port" or "[v6]:port" -> 0 if the host is a LAN address
is_lan_endpoint() {
  local h="$1"
  case "$h" in \[*) h="${h#\[}"; h="${h%%\]*}" ;; *) h="${h%:*}" ;; esac
  h="$(printf '%s' "$h" | /usr/bin/tr 'A-F' 'a-f')"
  [[ "$h" =~ $LAN_ADDR_RE ]]
}

# One result from `tailscale ping` output on stdin:
#   ok (answered over the internet: DERP or a public address) | lan (answered
#   only over the LAN) | noreply (explicit failure) | nothing (inconclusive)
ping_result_from() {
  local out via; out="$(cat)"
  case "$out" in
    *pong*)
      via="$(printf '%s\n' "$out" | /usr/bin/sed -n 's/^pong from .* via \([^ ]*\) in .*/\1/p' | /usr/bin/tail -1)"
      if [ -n "$via" ] && is_lan_endpoint "$via"; then echo lan; else echo ok; fi ;;
    *"no reply"*|*"timed out"*) echo noreply ;;
  esac
}

# Online peers, best probes first: direct over the internet, then DERP-relayed,
# then direct over the LAN (see LAN_ADDR_RE).
TS_PEERS_JS='
const lanRe = new RegExp(LAN_RE);
const host = a => a.startsWith("[") ? a.slice(1, a.indexOf("]")) : a.slice(0, a.lastIndexOf(":"));
const rank = p => !p.CurAddr ? 1 : lanRe.test(host(p.CurAddr).toLowerCase()) ? 2 : 0;
const ps = Object.values(j.Peer || {}).filter(p => p.Online && (p.TailscaleIPs || []).length);
ps.sort((a, b) => rank(a) - rank(b) || (a.HostName || "").localeCompare(b.HostName || ""));'

# "<state> <up to 3 online peer IPs, best probes first>" from `tailscale status --json` on stdin.
# <state> is the BackendState, or "Stuck" when Tailscale has a node key but has
# never reached its control server: it sits in NoState/Starting, or reports
# Running while offline with no peers at all. That is what happens when it
# started before Mullvad and is pinned to the firewalled interface.
ts_info_from_json() {
  js_json "const LAN_RE = $(js_str "$LAN_ADDR_RE");$TS_PEERS_JS"'
let st = j.BackendState || "unknown";
const noControl = st === "NoState" || st === "Starting" ||
  (st === "Running" && !(j.Self || {}).Online && !Object.keys(j.Peer || {}).length);
if (j.HaveNodeKey && noControl) st = "Stuck";
return [st].concat(ps.slice(0, 3).map(p => p.TailscaleIPs[0])).join(" ");'
}

# A bash string as a JavaScript string literal (backslashes and quotes escaped)
js_str() { local s="${1//\\/\\\\}"; printf '"%s"' "${s//\"/\\\"}"; }

# "<self-ip> <magicdns-suffix|-> <peer-ip|-> <peer-dnsname|->" for status display
ts_summary_from_json() {
  js_json "const LAN_RE = $(js_str "$LAN_ADDR_RE");$TS_PEERS_JS"'
const p = ps[0] || {};
return [((j.Self || {}).TailscaleIPs || ["-"])[0], j.MagicDNSSuffix || "-",
        (p.TailscaleIPs || ["-"])[0], (p.DNSName || "-").replace(/\.$/, "")].join(" ");'
}

# A tailnet DNS suffix we are willing to write into /etc/resolver (strict hostname)
valid_domain() { [[ "$1" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]; }

uses_systemd() { [ -d /run/systemd/system ]; }

# "<ip> <name>" of the first online peer from `tailscale status` on stdin; $1 is this machine's own IP
ts_peer_from_status() { awk -v self="$1" '$1 ~ /^100\./ && $1 != self && $5 !~ /^offline/ && !/; offline/ { print $1, $2; exit }'; }

# tailscaled marks its own packets so that its rule 5210 sends them out the physical
# default route, where Mullvad's kill switch rejects them. Ask Mullvad's table first.
# That table is empty while Mullvad is disconnected, so the lookup then falls through.
transport_rule() { ip "$1" rule "$2" pref 5209 fwmark 0x80000/0xff0000 lookup 1836018789; }
