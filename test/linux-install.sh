#!/bin/bash
# Installs and uninstalls mullscale on this machine with its real init system (CI only, needs root).
# Mullvad and Tailscale are stand-ins that only exist.
# shellcheck disable=SC2329  # t and linux-root call the functions
set -u
cd "$(dirname "$0")/.." || exit 1
[ "${CI:-}" = true ] || { echo "this changes the machine it runs on; CI only" >&2; exit 1; }
fail=0
t() { local name=$1; shift; if "$@" >/dev/null 2>&1; then echo "ok   $name"; else echo "FAIL $name"; fail=1; fi; }
not() { ! "$@"; }
loaded() { nft list table inet mullscale && ip rule show pref 5209 | grep -q .; }
# Runs a command and fails if any change to the ruleset left the table missing.
guarded() {
  local log; log="$(mktemp)"
  nft monitor > "$log" & sleep 1; "$@"; sleep 1; kill $!
  awk '/^(add|delete) table inet mullscale/ { last = $1 }
       /^# new generation/ { n++; if (last == "delete") gap = 1 }
       END { exit gap || !n }' "$log"
}
printf '#!/bin/sh\nexit 1\n' > /usr/bin/tailscale
cat > /usr/bin/mullvad <<'STUB'
#!/bin/sh
case "$*" in
  "dns get") [ -e /run/blockers-off ] || printf 'Block ads: true\nBlock malware: false\nBlock adult content: true\n' ;;
  "dns set default") touch /run/blockers-off ;;
  *) exit 1 ;;
esac
STUB
chmod 755 /usr/bin/tailscale /usr/bin/mullvad

out="$(bash bin/mullscale install 2>&1)"; echo "$out"
t "install turns off Mullvad's content blockers" ls /run/blockers-off
t "and says how to turn them back on" grep -q "mullvad dns set default --block-ads --block-adult-content" <<<"$out"
t "exception loaded" loaded
failed_update() {
  touch /usr/local/share/mullscale/previous
  chown() { return 1; }; export -f chown
  bash bin/mullscale install; unset -f chown
  ls /usr/local/share/mullscale/previous
}
t "a failed update keeps the installed copy" failed_update
t "installed files are root's alone to write" not grep -q . <(find /usr/local/share/mullscale ! -user root -o -perm /022 ! -type l)
/usr/local/bin/mullscale install
t "reinstall from the installed copy" loaded
for cmd in install fix; do t "$cmd never unloads the firewall table" guarded /usr/local/bin/mullscale $cmd; done
nft delete table inet mullscale
status="$(/usr/local/bin/mullscale status 2>&1)"
t "status reports the missing firewall table" grep -q "firewall table missing" <<<"$status"
t "status runs without Tailscale" not grep -q "unbound variable" <<<"$status"
/usr/local/bin/mullscale fix
t "fix reloads it" loaded
if [ -d /run/systemd/system ]; then
  t "unit file is valid" systemd-analyze verify /etc/systemd/system/mullscale.service
  starts_at_boot() { systemctl is-enabled mullscale.service; }
  no_boot() { systemctl disable mullscale.service; }
else
  starts_at_boot() { rc-update show default | grep mullscale; }
  no_boot() { rc-update del mullscale default; }
fi
t "starts at boot" starts_at_boot
no_boot
/usr/local/bin/mullscale fix
t "fix does not turn starting at boot back on" not starts_at_boot
/usr/local/bin/mullscale uninstall
t "uninstall removes the firewall table" not nft list table inet mullscale
for f in /usr/local/share/mullscale /usr/local/bin/mullscale /etc/systemd/system/mullscale.service /etc/init.d/mullscale; do
  t "uninstall removes $f" not ls -d "$f"
done
t "uninstall removes the routing rules" not grep -q 5209: <(ip rule; ip -6 rule)
exit $fail
