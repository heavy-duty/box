#!/usr/bin/env bash
# door.sh — does 'box expose' do what it promises, on a real box (#324)?
#
#   bash drill/door.sh <box> [<user> [<tenant>]]
#
# Opens doors to a running box and measures them from both sides. As you; or as
# <user> to that user's box, or as <user>, a member of the shared <tenant>, to
# the tenant's. Prints 9 lines, 'ok ...' or 'no ...': drill.sh and multiuser.sh
# count them. Exit 0: all are ok. Needs root or sudo, and Debian's perl-base in
# the box, as 'box expose' itself does.
set -uo pipefail

case "$#" in 1|2|3) ;; *) echo "usage: door.sh <box> [<user> [<tenant>]]" >&2; exit 2 ;; esac
box="$1" user="${2:-}" tenant="${3:-}" port=8091 bad=0
root=(); [ "$(id -u)" -eq 0 ] || root=(sudo)
# multiuser.sh pins the admin's project in the environment: not for the user.
me=(); [ -z "$user" ] || me=("${root[@]}" env -u INCUS_PROJECT runuser -u "$user" --)
as=(); [ -z "$tenant" ] || as=(--as "$tenant")
owner="${tenant:-$user}"; project=(); [ -z "$owner" ] || project=(--project "user-$(id -u "$owner")")
d="$(mktemp -d)" || exit 2; chmod 755 "$d"
yes() { echo "ok $*"; }
bad() { echo "no $*"; bad=1; }
in_box() { timeout -k 5 60 incus "${project[@]}" exec "$box" -T -- "$@"; }

# In the box, on its own 127.0.0.1 only: sends back what it gets, then "end".
cat > "$d/server" <<'PERL'
use IO::Socket::INET; $SIG{CHLD} = "IGNORE";
my $l = IO::Socket::INET->new(LocalAddr => "127.0.0.1", LocalPort => $ARGV[0], Listen => 200, ReuseAddr => 1) or die "no port: $!";
if (fork) { exit } open STDIN, "/dev/null"; open STDOUT, ">/dev/null"; open STDERR, ">/dev/null"; require POSIX; POSIX::setsid();
while (1) { my $c = $l->accept or next; next if fork; my $b; while (sysread($c, $b, 65536)) { my $o = 0; $o += syswrite($c, $b, length($b) - $o, $o) while $o < length $b } syswrite($c, "end"); exit }
PERL
# On the host. echo: stdin there and back. talk <s>: a byte there and back, <s>
# seconds of silence, and again. hold: says "in", then how the connection ended.
cat > "$d/client" <<'PERL'
use IO::Socket::UNIX; $| = 1; my ($to, $do, $n) = @ARGV; my $b;
my $s = IO::Socket::UNIX->new($to) or do { print "refused: $!\n"; exit 1 };
if ($do eq "echo") {
  if (!fork) { while (sysread(STDIN, $b, 65536)) { my $o = 0; $o += syswrite($s, $b, length($b) - $o, $o) while $o < length $b } shutdown($s, 1); exit }
  while (sysread($s, $b, 65536)) { syswrite(STDOUT, $b) } exit;
}
syswrite($s, "x"); sysread($s, $b, 1) or do { print "nothing\n"; exit 1 };
if ($do eq "talk") { sleep $n; syswrite($s, "y"); sysread($s, $b, 1); print "$b\n"; exit }
print "in\n"; print sysread($s, $b, 1) ? "more\n" : "cut\n";
PERL
chmod 644 "$d/server" "$d/client"

state() {   # what must not change: the ACL, every nft rule, the box's config
  # Of a counter only the numbers go, which other traffic moves. A VM's clock offset
  # is written down by the VM itself, at any time.
  incus network acl show box-isolate && "${root[@]}" nft list ruleset | sed -E 's/packets [0-9]+ bytes [0-9]+//' \
    && incus "${project[@]}" config show --expanded "$box" | sed '/volatile\.vm\.rtc_offset:/d'
}
open_door() {   # sets 'pid' and 'sock'
  local _; : > "$d/said"; sock=""
  # INT is ignored in what a script starts in the background, and HUP under nohup;
  # both are measured here.
  # shellcheck disable=SC2016  # expands in the shell it starts
  "${me[@]}" perl -e '$SIG{INT} = $SIG{HUP} = "DEFAULT"; exec @ARGV' sh -c 'echo "pid $$"; exec "$@"' _ box "${as[@]}" expose "$box" "$port" >> "$d/said" 2>&1 </dev/null &
  for _ in $(seq 300); do
    sock="$(sed -nE 's/^ *ssh -L [0-9]+:([^ ]+) .*/\1/p' "$d/said")"; [ -z "$sock" ] || break
    sleep 0.1
  done
  pid="$(sed -n 's/^pid //p' "$d/said")"; sleep 0.3
  [ -n "$sock" ] && [ -n "$pid" ]
}
left() {   # what still runs in the box for a door, given ten seconds to end
  local n=""; for _ in $(seq 10); do n="$(in_box pgrep -fc '^perl -e .*pack_sockaddr_in' </dev/null)"; [ "$n" != 0 ] || break; sleep 1; done
  [ "$n" = 0 ] || echo "${n:-?} processes in the box"
}
ends_by() {   # ends_by <signal>: with a connection open
  : > "$d/held"
  "${me[@]}" perl "$d/client" "$sock" hold > "$d/held" 2>&1 & local c=$! gone=""
  for _ in $(seq 100); do ! grep -q in "$d/held" || break; sleep 0.1; done
  "${root[@]}" kill "-$1" "$pid"
  for _ in $(seq 100); do kill -0 "$c" 2>/dev/null || { gone=1; break; }; sleep 0.1; done
  [ -n "$gone" ] || "${root[@]}" pkill -f "$d/client"
  wait "$c" 2>/dev/null
  [ "$(paste -sd' ' "$d/held")" = "in cut" ] || echo "its connection said: $(paste -sd' ' "$d/held")"
  left
}
clean() {
  trap '' INT TERM
  [ -z "${pid:-}" ] || "${root[@]}" kill "$pid" 2>/dev/null
  in_box pkill -f '^perl /tmp/box-door-server' </dev/null >/dev/null 2>&1; in_box rm -f /tmp/box-door-server </dev/null >/dev/null 2>&1
  rm -rf "$d"
}
trap 'exit 130' INT TERM
trap clean EXIT

if ! in_box sh -c 'cat > /tmp/box-door-server' < "$d/server" || ! in_box perl /tmp/box-door-server "$port" </dev/null; then
  echo "door.sh: could not start a server in $box" >&2; exit 2
fi
state > "$d/before" || { echo "door.sh: could not read the ACL, the nft rules or the config of $box" >&2; exit 2; }

if open_door; then yes "box expose ${as[*]} $box $port: open, with no admin and no sudo by the caller"
else bad "box expose did not open: $(paste -sd' ' "$d/said")"; exit 1; fi

head -c 20000000 /dev/urandom > "$d/data"; { cat "$d/data"; printf end; } > "$d/want"; chmod 644 "$d/data"
if "${me[@]}" perl "$d/client" "$sock" echo < "$d/data" | cmp -s - "$d/want"
then yes "a server on the box's own 127.0.0.1 answers, 20 MB there and back unchanged, and a half-closed connection is answered to its end"
else bad "20 MB did not come back unchanged through the door"; fi

head -c 200000 "$d/data" > "$d/small"; { cat "$d/small"; printf end; } > "$d/wantsmall"; chmod 644 "$d/small"
all=(); good=0
for _ in $(seq 20); do "${me[@]}" perl "$d/client" "$sock" echo < "$d/small" | cmp -s - "$d/wantsmall" & all+=($!); done
for c in "${all[@]}"; do ! wait "$c" || good=$((good + 1)); done
if [ "$good" -eq 20 ]; then yes "20 connections at once, each unchanged"; else bad "of 20 connections at once $good came through"; fi

out="$("${me[@]}" perl "$d/client" "$sock" talk 20)"
if [ "$out" = y ]; then yes "a connection that is silent for 20 seconds goes on after it"; else bad "a silent connection said '$out' after 20 seconds"; fi

mode="$("${root[@]}" stat -c '%U %a' "$sock" "$(dirname "$sock")" | paste -sd' ')"; who="${user:-$(id -un)}"
out="$("${root[@]}" runuser -u nobody -- perl "$d/client" "$sock" hold 2>&1)"
if [ "$mode" = "$who 600 $who 700" ] && [[ "$out" == refused:* ]]; then yes "the socket is $who's alone, and another user of the host is $out"
else bad "the socket is '$mode', and to another user it says '$out'"; fi

state > "$d/during"
out="$(ends_by INT)"; [ ! -e "$sock" ] || out+=" its socket"
if [ -z "$out" ]; then yes "^C cuts the connection and removes the socket, and no process is left in the box"; else bad "left after ^C: $out"; fi

open_door; out="$(ends_by KILL)"
case "$sock" in /tmp/box-expose.*/*) "${root[@]}" rm -rf -- "$(dirname "$sock")" ;; esac   # all that a kill -9 leaves
if [ -z "$out" ]; then yes "kill -9 cuts the connection too, and no process is left in the box"; else bad "left after kill -9: $out"; fi

if open_door && out="$("${me[@]}" perl "$d/client" "$sock" talk 0)" && [ "$out" = y ]
then yes "the next door opens after it, and answers"; else bad "no door after kill -9: $(paste -sd' ' "$d/said")"; fi
out="$(ends_by HUP)"

state > "$d/after"
if [ -z "$out" ] && cmp "$d/before" "$d/during" >&2 && cmp "$d/before" "$d/after" >&2
then yes "the ACL, the host's nft rules and the box's config are the same before, during and after"
else bad "a door changed something (or did not end by HUP: ${out:-it did}): $(diff "$d/before" "$d/during" | head -5; diff "$d/before" "$d/after" | head -5)"; fi
[ "$bad" -eq 0 ]
