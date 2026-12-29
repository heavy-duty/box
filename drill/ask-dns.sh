# shellcheck shell=bash
# Sourced by doctor.sh, drill.sh and multiuser.sh.
#
# Does the gateway's DNS server give a box away (#347)? It has to be asked itself: a
# box's own resolver keeps a name without a dot to itself, so 'getent' in a box finds
# nothing while the server would tell. Hence a resolv.conf that only this shell sees.
# A public name comes last: where that gets no answer, silence proves nothing.
# shellcheck disable=SC2016  # expands in that shell
ASK_DNS='f="$(mktemp)" && printf "nameserver %s\nsearch .\noptions timeout:2 attempts:2\n" "$1" >"$f" && mount --bind "$f" /etc/resolv.conf || exit 2
rm -f "$f"; shift
for n; do getent -s dns hosts "$n"; done
getent -s dns hosts deb.debian.org >/dev/null'

# dns_tells <name> <its address> <gateway> [<command that runs one in a box>...]
# 1: the server tells the address or the name, and this prints the answer. 0: neither.
# 2: it was not asked, or answers nothing at all.
dns_tells() {
  local name="$1" ip="$2" gw="$3" out rc; shift 3
  [ -n "$name" ] && [ -n "$ip" ] && [ -n "$gw" ] || return 2
  out="$("$@" unshare -m sh -c "$ASK_DNS" _ "$gw" "$name" "$name.incus" "$ip" 2>/dev/null </dev/null)"; rc=$?
  ! grep -m1 -wF -- "$ip" <<<"$out" || return 1
  [ "$rc" -eq 0 ] || return 2
}
