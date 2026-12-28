#!/usr/bin/env bash
# clone-offline.sh — is a clone ready as fast without name lookups as with them (#320)?
#
#   bash drill/clone-offline.sh <box>[/<snapshot>]
#
# Makes two clones of a box, one after the other, and times each from 'box new'
# until 'box wait-ready --booted' returns. While the second is made, the host
# drops the DNS queries to the gateway, those of every box on it, so each lookup
# has to run out. A clone that repeats a first-boot step that needs the network takes minutes
# longer then. Exit 0: the second took at most a minute longer than the first.
# The clones are called cbopen and cbcut, and are removed. Needs sudo, for nft.
set -uo pipefail

[ "$#" -eq 1 ] || { echo "usage: clone-offline.sh <box>[/<snapshot>]" >&2; exit 2; }
src="$1"
have="$(incus list --format csv --columns n </dev/null)" || { echo "clone-offline: cannot read the list of instances" >&2; exit 2; }
if grep -qxE 'cbopen|cbcut' <<<"$have"; then
  echo "clone-offline: there is an instance called cbopen or cbcut already. Remove it first." >&2
  exit 2
fi

log="$(mktemp)" || exit 2
blocked=""
clean() {
  trap '' INT TERM
  if [ -n "$blocked" ] && ! sudo nft delete table inet cbdrill; then
    echo "clone-offline: the boxes' DNS is still blocked. Run: sudo nft delete table inet cbdrill" >&2
  fi
  rm -f "$log"
  box rm cbopen --force </dev/null >/dev/null 2>&1
  box rm cbcut --force </dev/null >/dev/null 2>&1
}
trap 'exit 130' INT TERM
trap clean EXIT

ready() {   # ready <name>: sets 'took'
  local t0=$SECONDS
  if ! { box new --name "$1" --from "$src" --memory 1GiB && box wait-ready "$1" --booted --timeout 900; } >"$log" 2>&1 </dev/null; then
    echo "clone-offline: $1 did not become ready after $((SECONDS - t0))s:" >&2
    tail -n 15 "$log" | sed 's/^/    /' >&2
    exit 1
  fi
  took=$((SECONDS - t0))
}
resolves() { timeout -k 5 60 incus exec "$1" -- getent hosts deb.debian.org </dev/null >/dev/null 2>&1; }

ready cbopen; open=$took
resolves cbopen || { echo "clone-offline: a clone resolves no names, so there is nothing to compare" >&2; exit 1; }
box rm cbopen --force </dev/null >/dev/null 2>&1

blocked=1
sudo nft -f - <<'N' || { blocked=""; echo "clone-offline: could not block DNS" >&2; exit 1; }
add table inet cbdrill
add chain inet cbdrill input { type filter hook input priority -10 ; }
add rule inet cbdrill input iifname "boxnet" meta l4proto { tcp, udp } th dport 53 drop
N
ready cbcut; cut=$took
! resolves cbcut || { echo "clone-offline: DNS was not blocked, so this run says nothing" >&2; exit 1; }

echo "clone-offline: ready after ${open}s with name lookups, ${cut}s without"
[ "$cut" -le $((open + 60)) ]
