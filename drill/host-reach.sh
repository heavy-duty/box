#!/usr/bin/env bash
# host-reach.sh — does a box reach a program on this host, and is it known there (#309)?
#
#   bash drill/host-reach.sh socket <container box>
#   bash drill/host-reach.sh vsock <VM box>
#
# socket: the box gets a host socket with 'box socket', and reaches it, also after
# a stop and a start. A clone of the box starts without it, and after --remove
# nothing answers any more. The clone is called cbreach, and is removed.
# vsock: the box connects to a vsock listener here, and the CID that the host's
# kernel gives for it is the one in 'box info --json'.
#
# Exit 0: all of it holds. The box must be running. It and this host need python3.
set -uo pipefail

command -v python3 >/dev/null || { echo "host-reach: needs python3 on this host" >&2; exit 2; }
case "$#:${1:-}" in 2:socket|2:vsock) ;; *) echo "usage: host-reach.sh socket|vsock <box>" >&2; exit 2 ;; esac
mode="$1" b="$2" listener="" given=""
if [ "$mode" = socket ] && box info cbreach >/dev/null 2>&1 </dev/null; then
  echo "host-reach: there is a box called cbreach already. Remove it first." >&2; exit 2
fi
fail() { echo "host-reach: $*" >&2; exit 1; }
dir="$(mktemp -d)" || exit 2
clean() {
  trap '' INT TERM
  [ -z "$listener" ] || kill "$listener" 2>/dev/null
  [ -z "$given" ] || box socket "$b" --remove </dev/null >/dev/null 2>&1
  [ "$given" != clone ] || box rm cbreach --force </dev/null >/dev/null 2>&1
  rm -rf "$dir"
}
trap 'exit 130' INT TERM
trap clean EXIT

# Answers each connection with 'you are <who>'. For vsock that is the peer's CID.
cat > "$dir/listen.py" <<'P'
import socket, sys
if sys.argv[1] == "vsock":
    s = socket.socket(socket.AF_VSOCK); s.bind((socket.VMADDR_CID_ANY, socket.VMADDR_PORT_ANY))
else:
    s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[2])
s.listen(16)
print(s.getsockname()[1] if sys.argv[1] == "vsock" else "ready", flush=True)
while True:
    c, peer = s.accept()
    try:
        c.settimeout(5); c.recv(100)
        c.sendall(b"you are %s" % str(peer[0] if sys.argv[1] == "vsock" else sys.argv[3]).encode())
    except OSError:
        pass
    c.close()
P
# 'refused' is an answer too: a timeout or a failed exec must not pass for one.
ask="import socket, sys
s = socket.socket(socket.AF_VSOCK if sys.argv[1] == 'vsock' else socket.AF_UNIX); s.settimeout(10)
try:
    s.connect((2, int(sys.argv[2])) if sys.argv[1] == 'vsock' else sys.argv[2])
    s.sendall(b'who am I'); print(s.recv(100).decode() or 'refused')
except (ConnectionError, FileNotFoundError):
    print('refused')"
answer() { timeout -k 5 30 incus exec "$1" -- python3 -c "$ask" "$mode" "$2" </dev/null 2>&1 | tail -n 1; }

python3 "$dir/listen.py" "$mode" "$dir/box.sock" "$b" > "$dir/said" &
listener=$!
for _ in $(seq 1 50); do [ ! -s "$dir/said" ] || break; sleep 0.2; done
[ -s "$dir/said" ] || fail "the listener on this host did not start"

if [ "$mode" = vsock ]; then
  cid="$(incus config get "$b" volatile.vsock_id </dev/null)"
  [ -n "$cid" ] || fail "$b has no CID"
  [[ "$(box info "$b" --json </dev/null)" == *"\"volatile.vsock_id\":\"$cid\""* ]] || fail "box info --json does not have the CID of $b"
  got="$(answer "$b" "$(cat "$dir/said")")"
  [ "$got" = "you are $cid" ] || fail "$b has the CID $cid, and got: $got"
  echo "host-reach: $b reaches a vsock listener on the host, which knows it by its CID $cid"
  exit 0
fi

at=/srv/host-reach.sock
reached() { local got; got="$(answer "$b" "$at")"; [ "$got" = "you are $b" ] || fail "$1, $b got: $got"; }
box socket "$b" "$dir/box.sock:$at" </dev/null || fail "box socket failed"
given=1
reached "after box socket"
[[ "$(box info "$b" </dev/null)" == *"$dir/box.sock → $at"* ]] || fail "box info does not show the socket"
{ box down "$b" && box start "$b" && box wait-ready "$b"; } </dev/null || fail "$b did not come back"
reached "after a stop and a start"
# shellcheck disable=SC2016  # $1 is the box's shell's
seen="$(timeout -k 5 30 incus exec "$b" -- sh -c 'test -e "$1" && echo yes || echo no' _ "$dir" </dev/null)"
[ "$seen" = no ] || fail "$b sees the host's directory $dir, or could not be asked"
given=clone
box new --name cbreach --from "$b" </dev/null >"$dir/clone" 2>&1 || { tail -n 5 "$dir/clone" >&2; fail "no clone of $b"; }
got="$(answer cbreach "$at")"; [ "$got" = refused ] || fail "a clone of $b is not refused, and got: $got"
box socket "$b" --remove </dev/null || fail "box socket --remove failed"
got="$(answer "$b" "$at")"; [ "$got" = refused ] || fail "after --remove $b is not refused, and got: $got"
echo "host-reach: $b reaches its one host socket, also after a restart; its clone does not"
