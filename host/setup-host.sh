#!/usr/bin/env bash
# One-time host setup: the pool, the isolated network and the box-profile profile.
# Idempotent. box's package has brought Incus, the firewall and the units (#332).
set -euo pipefail

self="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/$(basename "${BASH_SOURCE[0]}")"
here="$(dirname "$(dirname "$self")")"
# shellcheck source=SCRIPTDIR/network-set.sh
. "$here/host/network-set.sh"
# shellcheck source=SCRIPTDIR/profile-update.sh
. "$here/host/profile-update.sh"
# shellcheck source=SCRIPTDIR/record.sh
. "$here/host/record.sh"
# shellcheck source=SCRIPTDIR/disk.sh
. "$here/host/disk.sh"
# shellcheck source=SCRIPTDIR/user-socket.sh
. "$here/host/user-socket.sh"

# The restricted tier has nothing to do on a host that an admin has set up. On one
# that nobody has, sudo says whether this user may.
groups=" $(id -nG) "
if [ "$(id -u)" -ne 0 ] && [ -w "$user_socket" ] && [[ "$groups" != *" incus-admin "* ]] \
   && ip link show boxnet >/dev/null 2>&1; then
  echo "You have a grant (restricted tier): you manage your own boxes," >&2
  echo "and an admin has set this host up already. Nothing for you to do here." >&2
  exit 0
fi

# shellcheck source=SCRIPTDIR/as-root.sh
. "$(dirname "$0")/as-root.sh"
as_root "$self" "$@"
no_uninstall
# Two at once: the second waits.
[ -n "${BOX_LOCKED:-}" ] || BOX_LOCKED=1 exec flock -o "${BOX_RUN:-/run}/box-setup.lock" bash "$self" "$@"
# This host's Incus, in its default project, whatever the client has saved (#312).
export INCUS_PROJECT=default INCUS_REMOTE=local
# Never for ever: the next setup, grant and uninstall wait for this one's lock (#359). No
# answer is not a "no" either, so it ends the run, or the $(…) it stands in.
exec {say}>&2
incus() {
  local rc=0 limit=120
  [ "$1" != admin ] || limit=900   # it may format a disk
  timeout --foreground -k 5 "$limit" incus "$@" || rc=$?
  case "$rc" in 124|137)
    echo "ERROR: Incus did not answer 'incus $1 ${2:-}' in $limit seconds." >&"$say"
    echo "       If this ends here, see: sudo journalctl -u incus -n 50 ; then: box setup-host" >&"$say"
    exit 1 ;;
  esac
  return "$rc"
}

# --- The subnet: never build on one something already owns ------------------
# (#80.) The stack's subnet was hardcoded, and running setup-host INSIDE a box
# gave the guest a nested boxnet claiming the exact subnet and gateway of its
# own uplink: the guest then held its gateway's address as a LOCAL address,
# carried two connected routes for the subnet, and suffered intermittent,
# self-recovering egress blackouts nobody could attribute — the host looked
# clean the whole time. The flagship use case funnels agents toward doing
# exactly this (working on box, in a box), so the decision must happen BEFORE
# any mutation. An explicit BOX_SUBNET is honored or refused, never overridden;
# with no pin, choose_subnet below converges on an existing bridge or picks a
# free /24 itself — a drill inside a box now just works, zero flags.

# BOX_SUBNET must be a /24 with a zero host octet — a.b.c.0/24. Everything
# the stack derives from it assumes that shape, and a garbage value must die HERE,
# never inside Incus.
valid_subnet() {
  local o a="" b="" c="" rest=""
  case "$1" in *.0/24) ;; *) return 1 ;; esac
  IFS=. read -r a b c rest <<<"${1%/24}"
  [ "$rest" = 0 ] || return 1
  for o in "$a" "$b" "$c"; do
    case "$o" in ''|*[!0-9]*) return 1 ;; esac
    [ "${#o}" -le 3 ] && [ "$o" -le 255 ] || return 1
  done
}

# One address as dnsmasq takes it for a server: IPv4 or IPv6, and '#<port>' if need be.
valid_dns() {
  local o="(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])" a="$1"
  [[ "$a" != *"#"* ]] || { [[ "$a" =~ ^([^#]+)#[0-9]{1,5}$ ]] && a="${BASH_REMATCH[1]}"; } || return 1
  [[ ! "$a" =~ ^$o\.$o\.$o\.$o$ ]] || return 0
  # Eight groups, or fewer with one '::' for the others.
  [[ "$a" =~ ^([0-9A-Fa-f]{0,4}:){2,7}[0-9A-Fa-f]{0,4}$ && "$a" != *:::* && "$a" != *::*::* ]] || return 1
  [[ "$a" == *::* || "$a" =~ ^([0-9A-Fa-f]{1,4}:){7}[0-9A-Fa-f]{1,4}$ ]] && [[ ! "$a" =~ ^:[^:]|[^:]:$ ]]
}

# Who, other than box's own bridge, already owns an address inside $1?
# Prints the claimant and succeeds when the subnet is claimed by a FOREIGNER;
# stays silent and fails when it is free — or held only by boxnet, which is
# the legitimate re-run, converging a stack this script built before. The
# most telling claimant is the default route's gateway: if it sits inside the
# target subnet, this machine's own uplink lives there — i.e. this is almost
# certainly the inside of a box. Pure over `ip` output, so test/cli.sh can
# drive it against canned tables with a shim ip.
subnet_claimant() {
  local pfx hit
  pfx="${1%0/24}"
  hit="$(ip -4 route show default 2>/dev/null | awk -v p="$pfx" '
    { gw = ""; dev = ""
      for (i = 1; i < NF; i++) { if ($i == "via") gw = $(i+1); if ($i == "dev") dev = $(i+1) }
      if (index(gw, p) == 1 && dev != "boxnet") {
        print "this machine\047s own DEFAULT GATEWAY (" gw " via " dev ")"; exit } }')"
  if [ -z "$hit" ]; then
    hit="$(ip -4 -o addr show 2>/dev/null | awk -v p="$pfx" '
      $2 != "boxnet" && index($4, p) == 1 { print "interface " $2 " (" $4 ")"; exit }')"
  fi
  [ -n "$hit" ] && printf '%s\n' "$hit"
}

# The one place the stack's subnet is decided. Four deliberate cases (#80's
# fix #1, completed — the refusal shipped first, this adds the auto-pick):
#   1. explicit BOX_SUBNET       — use it; a foreign claimant or a disagreeing
#      bridge still REFUSES. An operator's pin is never silently overridden:
#      a script that says 10.90 gets 10.90 or a loud stop, never a surprise.
#   2. no pin, boxnet exists     — converge to the bridge's own subnet: the
#      bridge IS the pin (boxes hold leases on it; setup-host never
#      re-addresses it). What used to be an agree-gate refusal on a bare
#      re-run against a moved bridge is now plain convergence. A FOREIGN
#      claimant on the bridge's own subnet still refuses — that is #80's
#      poisoned state, and converging would rebuild on it.
#   3. no pin, no bridge, 10.88.0.0/24 free — the default, as always.
#   4. no pin, no bridge, default claimed   — the nested case (a drill or
#      rehearsal inside a box): scan 10.89.0.0/24 … 10.127.0.0/24 in order,
#      take the first free candidate, and say so loudly; refuse only when
#      EVERY candidate is claimed. The scan only ever runs bridge-less —
#      an existing bridge is case 2, which precedes it.
# Prints the chosen subnet on stdout, explains itself on stderr, fails when
# it refuses. BOX_GW and the bridge derive from the choice, which is why it
# happens here, before them. Pure over `ip` (via
# subnet_claimant and the bridge read), so test/cli.sh drives every case
# against canned tables with a shim ip.
choose_subnet() {
  local pin="$1" have_gw have_sub hit cand b
  # ('|| true': under pipefail, `ip … dev boxnet` on a fresh host — no such
  # device — would kill the script here instead of answering "no bridge".)
  have_gw="$(ip -4 -o addr show dev boxnet 2>/dev/null | awk '{ split($4, a, "/"); print a[1]; exit }' || true)"
  have_sub="${have_gw:+${have_gw%.*}.0/24}"

  if [ -n "$pin" ]; then
    if ! valid_subnet "$pin"; then
      echo "ERROR: BOX_SUBNET='$pin' is not a sane subnet — the stack takes a" >&2
      echo "       /24 with a zero host octet, e.g. BOX_SUBNET=10.89.0.0/24" >&2
      return 1
    fi
    if hit="$(subnet_claimant "$pin")"; then
      echo "ERROR: refusing to build boxnet on $pin — that subnet is already" >&2
      echo "       claimed here by $hit." >&2
      echo "       If that is this machine's uplink, you are INSIDE a box: a nested" >&2
      echo "       stack on the guest's own subnet captures its gateway address and" >&2
      echo "       blackholes its egress, intermittently (issue #80)." >&2
      echo "       Nothing was changed. Drop the pin to let setup-host auto-pick a" >&2
      echo "       free subnet, or pick one yourself:  BOX_SUBNET=<a.b.c.0/24> box setup-host" >&2
      return 1
    fi
    if [ -n "$have_sub" ] && [ "$have_sub" != "$pin" ]; then
      echo "ERROR: boxnet already exists on $have_sub and the target is $pin —" >&2
      echo "       setup-host converges an existing bridge, it never re-addresses one." >&2
      echo "       Re-run with the bridge's own subnet (a bare 'box setup-host'" >&2
      echo "       converges on it automatically):" >&2
      echo "         BOX_SUBNET=$have_sub box setup-host" >&2
      echo "       (or move the bridge first:  incus network set boxnet ipv4.address=${pin%.0/24}.1/24)" >&2
      return 1
    fi
    printf '%s\n' "$pin"
    return 0
  fi

  if [ -n "$have_sub" ]; then
    if hit="$(subnet_claimant "$have_sub")"; then
      echo "ERROR: boxnet lives on $have_sub, but that subnet is ALSO claimed here" >&2
      echo "       by $hit — the #80 poisoned state. Converging would rebuild on it." >&2
      echo "       Move the bridge off the claimed subnet first:" >&2
      echo "         incus network set boxnet ipv4.address=10.89.0.1/24" >&2
      echo "       then re-run:  box setup-host" >&2
      return 1
    fi
    if [ "$have_sub" != 10.88.0.0/24 ]; then
      echo "boxnet already lives on $have_sub — converging to it." >&2
      echo "(pin it explicitly with BOX_SUBNET=$have_sub if you script this host)" >&2
    fi
    printf '%s\n' "$have_sub"
    return 0
  fi

  if ! hit="$(subnet_claimant 10.88.0.0/24)"; then
    printf '10.88.0.0/24\n'
    return 0
  fi
  for b in {89..127}; do
    cand="10.$b.0.0/24"
    subnet_claimant "$cand" >/dev/null && continue
    echo "10.88.0.0/24 is claimed here by $hit —" >&2
    echo "most likely this machine IS a box (a nested drill or rehearsal, issue #80)." >&2
    echo "auto-picked $cand for this stack instead." >&2
    echo "(pin it explicitly with BOX_SUBNET=$cand if you script this host)" >&2
    printf '%s\n' "$cand"
    return 0
  done
  echo "ERROR: refusing to build boxnet — 10.88.0.0/24 is already claimed here by" >&2
  echo "       $hit, and so is every candidate through 10.127.0.0/24." >&2
  echo "       If that first claimant is this machine's uplink, you are INSIDE a" >&2
  echo "       box: a nested stack on the guest's own subnet captures its gateway" >&2
  echo "       address and blackholes its egress, intermittently (issue #80)." >&2
  echo "       Nothing was changed. Pick a free subnet yourself:" >&2
  echo "         BOX_SUBNET=<a.b.c.0/24> box setup-host" >&2
  return 1
}

read -rd '' -a dns <<<"${BOX_DNS:-}" || true
for i in ${dns[@]+"${dns[@]}"}; do
  valid_dns "$i" || { echo "ERROR: BOX_DNS takes addresses of DNS servers, with a space between, and '$i' is none. Nothing was changed." >&2; exit 1; }
done
BOX_SUBNET="$(choose_subnet "${BOX_SUBNET:-}")" || exit 1
BOX_GW="${BOX_SUBNET%.0/24}.1"

# Where the pool goes, decided here beside the subnet and for the same reason:
# both gates say "Nothing was changed", and that is only true up here. test/cli.sh
# holds the order the way it holds the subnet gate's.
BOX_STORAGE_SOURCE="${BOX_STORAGE_SOURCE:-}"
# btrfs and dir — the only two drivers this script creates — read 'source:' as
# a filesystem path or a block device. A relative one would be resolved by the
# DAEMON, against its idea of where it is standing and not yours, so it dies
# here rather than placing a pool somewhere nobody named.
case "$BOX_STORAGE_SOURCE" in
  ''|/*) ;;
  *) echo "ERROR: BOX_STORAGE_SOURCE must be an absolute path — got '$BOX_STORAGE_SOURCE'." >&2
     echo "       a block device ('/dev/sdb', which Incus formats and owns outright)" >&2
     echo "       or a path on an already-mounted filesystem ('/data/bulk/incus')." >&2
     echo "       Nothing was changed." >&2
     exit 1 ;;
esac
# The one shape the pass-through cannot carry. Everything else survives being
# quoted (below), but YAML FOLDS a line break inside a quoted scalar to a
# space, so '/data/a<newline>b' would reach Incus as '/data/a b' — a different
# path, silently, which is the whole defect #180 exists to close. Refusing a
# value this preseed cannot transmit faithfully is the opposite of refusing one
# Incus would have accepted: the gate is not second-guessing the placement, it
# is declining to lie about it. A tab and the other control characters go with
# it — same class, same reason, and none of them is a path anyone typed on
# purpose (panel round 3).
case "$BOX_STORAGE_SOURCE" in
  *[[:cntrl:]]*)
     echo "ERROR: BOX_STORAGE_SOURCE contains a control character (a newline or a tab)." >&2
     echo "       The preseed carries the source as a YAML scalar, and YAML" >&2
     echo "       folds a line break inside one to a space — so Incus would be handed a" >&2
     echo "       DIFFERENT path than you named, and the pool would be built somewhere" >&2
     echo "       nobody asked for." >&2
     echo "       Refusing rather than mangling it. Rename the directory, or place the" >&2
     echo "       pool on a path without one." >&2
     echo "       Nothing was changed." >&2
     exit 1 ;;
esac

# The size of a pool in a file (#340).
no_room() {
  echo "ERROR: no room for the pool 'default', so it was not made: $(disk_human "$host_free") are free on this host, which" >&2
  echo "       keeps $(disk_human "$(host_reserve "$host_size")") for itself. ${BOX_STORAGE_SIZE:+You asked for $BOX_STORAGE_SIZE. }A pool has 5 GiB or more." >&2
  echo "       Make room, or give the boxes a disk of their own: BOX_STORAGE_SOURCE=/dev/sdb box setup-host" >&2
}
# What Incus refuses for a new pool, before anything is changed (#362): it formats a disk only
# if that is empty, and makes a subvolume of anything else.
no_source() {   # no_source <source>: why it cannot be one, or false
  local kind has rc=0 at="$1"
  kind="$(LC_ALL=C stat -L -c %F -- "$at" 2>/dev/null)" || kind=""
  if [ "$kind" = "block special file" ]; then
    has="$(blkid -p -s TYPE -s PTTYPE -o value -- "$at" 2>/dev/null)" || rc=$?
    # It found nothing. That is a 0 for a partition, as it knows its number (#365).
    [ "$rc" -ne 2 ] && [ "$rc$has" != 0 ] || return 1
    echo "there is something on $at already (${has//$'\n'/, }), and Incus formats an empty disk only."
    echo "If nobody needs what is on it: sudo wipefs -a $(printf %q "$at"), which cannot be undone"
  elif [[ "$at" = /dev/* ]]; then echo "there is no disk $at on this host. Those it has: lsblk"
  else
    if [ -z "$kind" ]; then at="$(dirname "$at")"; kind="$(LC_ALL=C stat -L -c %F -- "$at" 2>/dev/null)" || kind=""; fi
    if [ "$kind" != directory ]; then echo "there is no directory $at"
    elif [ "$(stat -f -c %T -- "$at")" != btrfs ]; then echo "$at is not on a btrfs file system, and the pool would have to be"
    elif [ "$at" = "$1" ] && [ "$(stat -c %i -- "$at")" != 256 ]; then echo "$at is there already, and is no subvolume. Give a name that is free, and Incus makes it"
    else return 1
    fi
  fi
}
BOX_STORAGE_SIZE="${BOX_STORAGE_SIZE:-}"; pool_size=""
if [ -n "$BOX_STORAGE_SIZE" ]; then
  if [ -n "$BOX_STORAGE_SOURCE" ]; then echo "ERROR: BOX_STORAGE_SIZE is for a pool in a file of this host. BOX_STORAGE_SOURCE gives it another place, so take one. Nothing was changed." >&2; exit 1; fi
  pool_size="$(size_bytes "$BOX_STORAGE_SIZE")" || { echo "ERROR: BOX_STORAGE_SIZE must be a size such as 200GiB, not '$BOX_STORAGE_SIZE'. Nothing was changed." >&2; exit 1; }
  [ "$pool_size" -ge $((5 * GiB)) ] || { echo "ERROR: BOX_STORAGE_SIZE is $BOX_STORAGE_SIZE, and a pool has 5 GiB or more. Nothing was changed." >&2; exit 1; }
fi
# Here for the message before anything is changed, and again when the pool is made.
if [ -d "${INCUS_DISKS%/disks}/storage-pools/default" ]; then :
elif [ -n "$BOX_STORAGE_SOURCE" ]; then
  if why="$(no_source "$BOX_STORAGE_SOURCE")"; then
    echo "ERROR: BOX_STORAGE_SOURCE: ${why//$'\n'/$'\n'       }" >&2
    echo "       Nothing was changed." >&2; exit 1
  fi
elif read -r host_size _ host_free _ < <(host_df "$(dirname "${INCUS_DISKS%/disks}")"); then
  room=$((host_free - $(host_reserve "$host_size")))
  if [ "$room" -lt "${pool_size:-$((5 * GiB))}" ]; then no_room; echo "       Nothing was changed." >&2; exit 1; fi
fi

# The version of this host's Incus server, or nothing if none answers.
server_version() {
  incus info local: </dev/null 2>/dev/null \
    | awk '$1 == "server_version:" { gsub(/"/, "", $2); v = $2 } END { print v }' || true
}
# The package has loaded the rules already. Again, because rules that do not load are no
# error to dpkg, and without them Incus starts no box (#327).
if ! { systemctl enable --quiet box-firewall.service && systemctl restart box-firewall.service; }; then
  echo "ERROR: the host firewall could not be applied, and without it Incus starts no" >&2
  echo "       box (#327). See why, then run this again: systemctl status box-firewall" >&2
  exit 1
fi
have="$(server_version)"
if [ -z "$have" ]; then   # Debian's package leaves a socket that was there before it deaf
  systemctl restart incus.socket incus.service || true
  have="$(server_version)"
fi
case "$have" in
  7.0|7.0.*) echo "incus: server $have" ;;
  *) echo "ERROR: box needs an Incus 7.0 server, and this one says '${have:-nothing}'." >&2
     echo "       See: sudo incus info ; sudo journalctl -u incus -n 50" >&2
     exit 1 ;;
esac

# Storage pool + base config (safe to re-run: skipped once the pool exists).
# btrfs, and not the 'dir' that 'incus admin init --minimal' picks: there every snapshot
# and clone is a full copy (#29), and a box can write past its size (#351). So when
# btrfs cannot be made, setup stops. The rest of the preseed is what --minimal makes.
#
# WHERE that pool lives is a second decision, independent of the driver (#180).
# With no 'source:' key Incus creates the pool inside its own state directory,
# /var/lib/incus/storage-pools/default — on the root filesystem. Every box's
# root device then sits in that loop-backed image, so the disk a template asks
# for (20GiB by default) is charged against '/', and a whole fleet
# competes with the operating system for one partition. BOX_STORAGE_SOURCE is
# that placement and it is passed through to 'source:' VERBATIM: Incus reads a
# block device (/dev/sdb — formatted and owned outright, the recommended form)
# and a path on an already-mounted filesystem (/data/bulk/incus — shared with
# whatever else is there) through the same key, and this script telling the two
# apart would only be guessing at what Incus already knows. Unset emits no
# 'source:' line at all. Placement is HOST state, decided once with the pool, which is
# why it is a setup-host variable and not a 'box new' flag — box new owns no resize verb
# for the same reason (docs/box-design.md).

# Without BOX_STORAGE_SOURCE the pool is a file, as large as the host can give (#340):
# all that is free, minus a tenth of the file system and at least 20 GiB, which stay
# the host's. BOX_STORAGE_SIZE makes it smaller. The file is reserved in full at once,
# so that a full pool is the boxes' trouble and never the host's.

# The preseed's storage_pools block, composed in one place so test/cli.sh can
# drive every driver/source combination against it — and so the unset case is
# provably the same bytes it has always been.
#
# The source stands under 'config:', with the pool's other options. Incus reads a
# preseed strictly: beside the driver it is an unknown field, and the whole
# document is refused (#316).
#
# The source is a SINGLE-QUOTED YAML scalar, never a plain one. A plain scalar
# ends at ' #', YAML's comment marker, so '/data/bulk/a #archive' — a legal
# directory name and a legal Incus source — would reach the daemon as
# '/data/bulk/a', and where that prefix exists the pool is built somewhere
# nobody named, silently. That is exactly the defect #180 came to close,
# arriving through the front door instead. Quoting is also what makes the
# pass-through VERBATIM rather than nearly: inside single quotes every
# character is literal and only a quote needs escaping, by doubling it. The
# alternative — refusing such a value at the gate — would make this script the
# thing standing between the operator and a placement Incus accepts, which is
# the guessing the pass-through exists to avoid.
#
# A pool in a file has a size, and 'nodiscard' keeps what is reserved for it (#340).
pool_block() {
  local src="$2"
  printf 'storage_pools:\n- name: default\n  driver: %s\n' "$1"
  [ -z "$src" ] || printf "  config:\n    source: '%s'\n" "${src//\'/\'\'}"
  [ -z "${3:-}" ] || printf '  config:\n    size: "%s"\n    btrfs.mount_options: %s\n' "$3" "$POOL_MOUNT"
}

# One YAML scalar, off a 'key: value' line, with none of it lost. Reading such
# a line with awk's $2 stops at the first space — so a source with a space in
# it read back as a DIFFERENT path than the pool is on, and every report built
# from it named a directory that does not hold the boxes (#180, panel round 2).
# Everything after the first ':' is the value; whitespace around it is YAML's,
# not the value's.
#
# The quotes come off here because Incus puts them on: it emits any value plain
# YAML would mangle as a quoted scalar. Single-quoted is literal with '' for a
# quote; double-quoted needs \" and \\ undone. A bare pair of quotes is the
# recorded-but-EMPTY value every loop-backed pool carries in
# volatile.initial_source — the key being absent, not a source named '""', and
# handled here once rather than at each reader.
yaml_scalar() {
  local v="$1"
  v="${v#"${v%%[![:space:]]*}"}"
  v="${v%"${v##*[![:space:]]}"}"
  case "$v" in
    "'"*"'") v="${v#\'}"; v="${v%\'}"; v="${v//\'\'/\'}" ;;
    '"'*'"') v="${v#\"}"; v="${v%\"}"; v="${v//\\\"/\"}"; v="${v//\\\\/\\}" ;;
  esac
  printf '%s' "$v"
}

# That scalar, for one key of 'incus storage show' output. $1 is the key test
# (so indentation under 'config:' costs nothing), and the value is everything
# past the first colon — never a field.
yaml_value() {
  local key="$1" show="$2" line
  line="$(awk -v k="$key:" '$1 == k { sub(/^[[:space:]]*[^:]*:/, ""); print; exit }' <<<"$show")"
  yaml_scalar "$line"
}

# The INSTANCES named by a 'used_by:' list — one per line, project-qualified
# where Incus qualifies them, nothing at all when none. Text in, names out, so
# test/cli.sh drives it against canned 'incus network show' output the way it
# drives valid_subnet and pool_block (#227).
#
# One read answers "is anything attached?" because Incus computes used_by from
# every instance's EXPANDED devices: a box that reaches boxnet through the
# box-profile profile — which is every box — is listed here by its own name, beside
# the profiles. Reading the profile entries instead would need the names of the
# restricted tier's per-user profile copies, which 'box grant' creates and this
# script has never known. The profile entries are why the bridge cannot simply
# be deleted and rebuilt: clearing them to free the network breaks those grants
# with no lever to restore them, so the bridge is converged in place.
# doctor.sh carries a copy, as it does of yaml_scalar; test/cli.sh drives both.
used_by_instances() {
  printf '%s\n' "$1" | awk '
    /^used_by:/ { in_list = 1; next }
    in_list && /^ *- / {
      url = $2
      if (url !~ /^\/1\.0\/instances\//) next
      sub(/^\/1\.0\/instances\//, "", url)
      proj = ""
      if (match(url, /\?project=/)) {
        proj = substr(url, RSTART + 9)
        url  = substr(url, 1, RSTART - 1)
      }
      print (proj == "" ? url : url " (project " proj ")")
      next
    }
    in_list && /^[^[:space:]-]/ { in_list = 0 }
  '
}

# One key of the live pool's config, or nothing. Two probes: 'get' answers with
# an empty line for a key that was never recorded, which is indistinguishable
# from a refusal, and 'show' is the read this script already prints its driver
# from. Never fatal — '|| true' on both, and the awk reads a variable rather
# than a pipeline, so this cannot turn fatal later under 'shopt -s
# inherit_errexit' (bin/box's storage_driver carries the same note, #107).
# 'incus storage get' reads the pool's config map straight, with no volatile
# filtering, so a volatile.* key is a legitimate read here.
pool_cfg() {
  local key="$1" out show
  out="$(incus storage get default "$key" 2>/dev/null || true)"
  # 'get' prints the value itself, unquoted and whole — it is the read that
  # needs no unpicking. The 'show' fallback is YAML, so it goes through
  # yaml_value, which is where the quoting and the recorded-but-empty '""'
  # of a loop-backed pool are dealt with.
  if [ -z "$out" ]; then
    show="$(incus storage show default 2>/dev/null || true)"
    out="$(yaml_value "$key" "$show")"
  fi
  printf '%s' "$out"
}

# What filesystem does this path hold RIGHT NOW, as a UUID? Empty for anything
# that is not a block device, for a path that does not exist, and for a host
# with neither tool — all of which are "cannot be established", which the
# matcher below treats as a refusal and never as a pass.
#
# 'lsblk' first: it answers out of udev/sysfs. 'blkid' reads the superblock
# itself, which is the read INCUS ITSELF does to fill 'source' after formatting (fsUUID(),
# driver_btrfs.go, lxc/incus@90429bf), so the two answers are the same string
# by construction and the fallback cannot disagree with the primary.
dev_fs_uuid() {
  local dev="$1" uuid=""
  if command -v lsblk >/dev/null 2>&1; then
    uuid="$(lsblk --nodeps -rno UUID -- "$dev" 2>/dev/null | head -1 || true)"
  fi
  if [ -z "$uuid" ] && command -v blkid >/dev/null 2>&1; then
    uuid="$(blkid -s UUID -o value -- "$dev" 2>/dev/null | head -1 || true)"
  fi
  printf '%s' "$uuid"
}

# Is the live pool already at the requested source? Pure — requested, live,
# initial and what the request resolves to NOW in, exit status out — so
# test/cli.sh drives it directly.
#
# Two sources, because Incus keeps two. Handed a BLOCK DEVICE, the btrfs driver
# records what you gave it in 'volatile.initial_source', formats the device,
# then OVERWRITES 'source' with the new filesystem's UUID — a bare UUID, not a
# path (lxc/incus@90429bf, driver_btrfs.go). So a host set up with
# BOX_STORAGE_SOURCE=/dev/sdb reports 'source: 4ff9…' ever after, and reading
# live 'source' alone would make every re-run of the documented block-device
# form fire the migration refusal below at the pool it had just correctly
# placed. The 'dir' driver sets no initial source and mangles nothing, so the
# fall back to live 'source' is not a courtesy for old pools — it is the only
# correct read for that driver, and for every path-shaped source.
#
# But an initial source is a STRING RECORDED ONCE, at creation, and it was
# being used as proof of what a path names TODAY. Those are different facts,
# and they come apart the first time the kernel enumerates disks in a different
# order — a reboot, an added controller, a hot-plug. Then '/dev/sdb' is disk B
# while the pool is still on disk A, and the documented identical invocation
# used to answer "already placed there" about a disk it is not on: D3's silence
# wearing a success message (panel round 3). So where live 'source' is NOT a
# path — i.e. it is the UUID btrfs wrote after formatting a device — the
# historical string is proof only if the path still resolves to that
# filesystem. Where live 'source' IS a path, or absent, Incus mangled nothing,
# the string is the answer, and the textual comparison stands unchanged: every
# 'dir' pool, every mounted-path source.
#
# Three outcomes, because there are three facts: 0 placed, 1 placed somewhere
# else entirely, 2 made from this path but the path is not that disk now (or
# cannot be shown to be). 1 and 2 both refuse, and they refuse differently.
#
# A trailing slash is not a mismatch, on any of them.
pool_placed_at() {
  local want="$1" live="$2" initial="${3:-}" now="${4:-}"
  [ -n "$want" ] || return 1
  if [ "${want%/}" = "${live%/}" ]; then return 0; fi
  if [ -n "$initial" ] && [ "${want%/}" = "${initial%/}" ]; then
    case "$live" in
      ''|/*) return 0 ;;
    esac
    if [ -n "$now" ] && [ "$now" = "$live" ]; then return 0; fi
    return 2
  fi
  return 1
}

has_pool=""; ! incus storage show default >/dev/null 2>&1 </dev/null || has_pool=1
# A power cut in the first run, while Incus made the pool: it is made anew (#364).
unmade=""
if pool_pending default; then
  was="$(pool_cfg source)"; at="${INCUS_DISKS%/disks}/storage-pools/default"
  { echo "ERROR: Incus was cut off while it made the pool 'default'${was:+ on $was}, and did not finish it. Nothing was changed."
    echo "       Look whether that is the disk that you mean, with nothing in the folders on it: lsblk -o NAME,SIZE,FSTYPE,LABEL,UUID; sudo ls -R $(printf %q "$at")"
    echo "       If it is, delete the pool, and then run this again:"
    echo "         sudo incus storage delete default; sudo umount $(printf %q "$at"); sudo rmdir $(printf %q "$at")"
    if [ -b "$was" ]; then echo "         sudo wipefs -a $(printf %q "$was")   (it cannot be undone)"; fi; } >&2
  exit 1
fi
if pool_unmade default; then
  if ! grep -qx "incus-init pool" "$box_record" 2>/dev/null; then
    echo "ERROR: Incus was cut off while it made the pool 'default', and it was not box that made it. Nothing is on it." >&2
    echo "       Nothing was changed. Delete it, then run this again: sudo incus storage delete default" >&2
    exit 1
  fi
  was="$(pool_cfg source)"
  # A disk can have another name after a boot, and Incus formats it: so it has to be said again (#365).
  if [ -n "$was" ] && [ -z "$BOX_STORAGE_SOURCE" ]; then
    echo "ERROR: Incus was cut off while it made the pool 'default' on $was, so nothing is in that pool. Nothing was changed." >&2
    echo "       Look whether that is still the disk that you mean (lsblk), and name it again: BOX_STORAGE_SOURCE=$(printf %q "$was") box setup-host" >&2
    echo "       For a pool in a file of this host: sudo incus storage delete default; box setup-host" >&2
    exit 1
  fi
  unmade="$(size_bytes "$(incus storage get default size </dev/null)")" || unmade=none
  has_pool=""
  # Not looked at above, as the pool's folder is there.
  if [ -n "$BOX_STORAGE_SOURCE" ] && why="$(no_source "$BOX_STORAGE_SOURCE")"; then
    echo "ERROR: BOX_STORAGE_SOURCE: ${why//$'\n'/$'\n'       }" >&2
    echo "       Incus was cut off while it made the pool 'default'${was:+ on $was}. A btrfs with the label 'default' can be from that, and is empty then. Look first: lsblk -o NAME,SIZE,FSTYPE,LABEL,UUID" >&2
    echo "       Nothing was changed." >&2; exit 1
  fi
fi
# An existing pool keeps its size (#340).
if [ -n "$pool_size" ] && [ -n "$has_pool" ]; then
  have="$(incus storage get default size 2>/dev/null </dev/null || true)"; have="$(size_bytes "$have")" || have=""
  if [ "$have" != "$pool_size" ]; then
    if [ "$pool_size" -lt "${have:-0}" ]; then
      echo "ERROR: the pool 'default' is there already, with $(disk_human "$have"), and a pool cannot be made smaller. Nothing was changed. Run this again without BOX_STORAGE_SIZE" >&2
      exit 1
    fi
    echo "ERROR: the pool 'default' is there already, with $([ -n "$have" ] && disk_human "$have" || echo "no size of its own"). It was not changed. To enlarge it:" >&2
    echo "       incus storage set default size=$BOX_STORAGE_SIZE, and then run this again without BOX_STORAGE_SIZE" >&2
    exit 1
  fi
fi

if [ -n "$has_pool" ]; then
  # The pool exists, so the preseed below is skipped — and with it any chance
  # of honoring a placement. That skip used to be SILENT: setting
  # BOX_STORAGE_SOURCE on a host that already has a pool did nothing and said
  # nothing, and the operator learned it from 'df' weeks later. That silence is
  # the defect this refusal closes (#180). Moving a pool that already carries
  # boxes means moving every box's root device — a migration with its own risk,
  # its own confirmation and its own drill leg, deliberately not this script's.
  if [ -n "$BOX_STORAGE_SOURCE" ]; then
    live="$(pool_cfg source)"
    initial="$(pool_cfg volatile.initial_source)"
    if [ -z "$live" ] && [ -z "$initial" ]; then
      echo "ERROR: BOX_STORAGE_SOURCE=$BOX_STORAGE_SOURCE was requested, but the live pool" >&2
      echo "       'default' reports NO source at all — so this run cannot prove it is" >&2
      echo "       already placed there, and creating it again is not on the table." >&2
      echo "       read it by hand:  incus storage show default" >&2
      echo "       The pool was not changed." >&2
      exit 1
    fi
    # What the requested path names on this machine at this moment — read once,
    # here, so the matcher stays pure and the suite can contradict it.
    now="$(dev_fs_uuid "$BOX_STORAGE_SOURCE")"
    placed=0; pool_placed_at "$BOX_STORAGE_SOURCE" "$live" "$initial" "$now" || placed=$?
    if [ "$placed" -eq 2 ]; then
      # The pool WAS made from this path, and the path is not that disk now.
      # Refusing here is not pedantry: proceeding would tell an operator their
      # boxes are on the disk currently answering to that name, and they are
      # not — which is exactly the belief #180 exists to stop a script creating.
      echo "ERROR: the storage pool 'default' was made from $BOX_STORAGE_SOURCE, but that" >&2
      echo "       path does not name the disk the pool is on now." >&2
      echo "         live:      ${live:-<none reported>}  (the filesystem UUID Incus wrote when it formatted the device)" >&2
      echo "         made from: $initial" >&2
      echo "         requested: $BOX_STORAGE_SOURCE" >&2
      if [ -n "$now" ]; then
        echo "         and $BOX_STORAGE_SOURCE now holds: $now" >&2
      else
        echo "         and $BOX_STORAGE_SOURCE holds no filesystem this run could read" >&2
        echo "                    (no such device, not a block device, or no lsblk/blkid here)" >&2
      fi
      echo "       A device NAME is assigned in enumeration order and can move across a" >&2
      echo "       reboot; the filesystem UUID above cannot. So this run cannot prove the" >&2
      echo "       pool is where you asked, and saying it is would be the silence this" >&2
      echo "       check exists to remove." >&2
      echo "       Find the disk that holds it:  lsblk -o NAME,UUID   |   blkid -t UUID=${live:-<uuid>}" >&2
      echo "       ...then name THAT device, or unset BOX_STORAGE_SOURCE to re-run this" >&2
      echo "       script against the host as it stands." >&2
      echo "       The pool was not changed." >&2
      exit 1
    fi
    if [ "$placed" -ne 0 ]; then
      echo "ERROR: the storage pool 'default' already exists somewhere else." >&2
      echo "         live:      ${live:-<none reported>}" >&2
      # The device the operator actually named, whenever Incus still knows it:
      # a refusal whose 'live' is a bare UUID names no disk anybody can act on.
      if [ -n "$initial" ] && [ "${initial%/}" != "${live%/}" ]; then
        echo "         made from: $initial" >&2
      fi
      echo "         requested: $BOX_STORAGE_SOURCE" >&2
      case "$live" in
        ''|/*) ;;
        *) echo "       ('live' is not a path because Incus formats a block device and then" >&2
           echo "        records the new filesystem's UUID as the pool's source.)" >&2 ;;
      esac
      echo "       A pool is created once, so re-running with BOX_STORAGE_SOURCE set does" >&2
      echo "       NOT move it — and pretending otherwise is how a host ends up filling" >&2
      echo "       its root disk while its operator believes the boxes live elsewhere." >&2
      echo "       Moving a pool that carries boxes means moving every box's root device:" >&2
      echo "       that is a migration, not a re-run (issue #180). To re-run this script" >&2
      echo "       against the host as it stands, unset BOX_STORAGE_SOURCE." >&2
      echo "       The pool was not changed." >&2
      exit 1
    fi
    # Report the device the operator named, not the UUID it became: on the
    # block-device form those differ, and the UUID answers a question nobody
    # asked. Where they are the same (every 'dir' pool, every path source) this
    # is the line it always was.
    if [ -n "$initial" ] && [ "${initial%/}" != "${live%/}" ]; then
      echo "storage: pool 'default' source = $initial (already placed there; Incus records it as '$live'; nothing to do)"
    else
      echo "storage: pool 'default' source = $live (already placed there; nothing to do)"
    fi
  fi
fi

# --- From here on it changes the host (#362) ----------------------------------
stack="${BOX_VAR:-/var}/lib/box/stack"   # settable for the tests
if [ ! -e "$box_record" ] && [ ! -e "$stack" ]; then
  echo "NOTE: box's installer did not install this, so there is no record of the host as it was," >&2
  echo "      and 'box uninstall --everything' does not work here (#321)." >&2
fi
# While this is here the package does not let itself be removed (prerm).
install -D -m 644 /dev/null "$stack"

first=""   # for the last line
# Root needs no group. Whoever ran this does, for box's other commands.
if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ] && [[ " $(id -nG "$SUDO_USER") " != *" incus-admin "* ]]; then
  echo "group $SUDO_USER incus-admin" | record
  usermod -aG incus-admin "$SUDO_USER"
  echo "added $SUDO_USER to incus-admin"
  first=" (first log out and in again: $SUDO_USER is in the group incus-admin only from the next login on)"
fi

if [ -n "$unmade" ]; then
  incus storage delete default </dev/null >/dev/null || { echo "ERROR: the pool 'default' was never finished, and could not be deleted to make it anew (see above). First run: box teardown-host" >&2; exit 1; }
  echo "storage: pool 'default' was never finished, and nothing was on it. It is made anew"
fi
if [ -z "$has_pool" ]; then
  if [ -z "$BOX_STORAGE_SOURCE" ]; then
    room="$(host_room)" || { echo "ERROR: could not read the free space of this host" >&2; exit 1; }
    if [ -z "$pool_size" ]; then
      pool_size=$((room / 1048576 * 1048576))
      # The size that the run before was asked for.
      [[ ! "$unmade" =~ ^[0-9]+$ ]] || [ "$unmade" -ge "$pool_size" ] || pool_size=$unmade
    fi
    if [ "$pool_size" -gt "$room" ] || [ "$pool_size" -lt $((5 * GiB)) ]; then
      read -r host_size _ host_free _ < <(host_df "${INCUS_DISKS%/disks}") || true
      no_room
      exit 1
    fi
  fi
  [ ! -b "$BOX_STORAGE_SOURCE" ] || echo "disk $BOX_STORAGE_SOURCE" | record
  { echo "incus-init pool"
    incus profile device list default 2>/dev/null | grep -qx root || echo "incus-init profile"
    incus network show incusbr0 >/dev/null 2>&1 || echo "incus-init network"; } | record
  if ! incus admin init --preseed <<PRESEED
$(pool_block btrfs "$BOX_STORAGE_SOURCE" "$pool_size")
networks:
- name: incusbr0
  type: bridge
profiles:
- name: default
  devices:
    root:
      path: /
      pool: default
      size: 10GiB
      type: disk
    eth0:
      name: eth0
      network: incusbr0
      type: nic
PRESEED
  then
    echo "ERROR: Incus could not make its storage pool and network, and says why above. Mend" >&2
    echo "       that, then run: box setup-host" >&2
    exit 1
  fi
  # Report both halves: the driver decides whether a clone is near-free, the
  # source decides which disk fills up (#180).
  #
  # The driver comes off 'show' because it is not a config key and 'incus
  # storage get' would not answer for it; the source goes through pool_cfg,
  # the same read the re-run above uses, so this line says what that one says.
  pool_show="$(incus storage show default 2>/dev/null || true)"
  echo "storage: pool 'default' driver = $(yaml_value driver "$pool_show")"
  pool_live="$(pool_cfg source)"
  pool_initial="$(pool_cfg volatile.initial_source)"
  if [ -n "$pool_live" ]; then
    # Name the device the operator just typed, not the UUID it became. This is
    # the ONE run where they are guaranteed to differ on the documented
    # block-device form — btrfs has just formatted the disk and written the new
    # filesystem's UUID over 'source' — and it was the one line still answering
    # with the UUID alone, while the re-run and 'box doctor' name the disk.
    if [ -n "$pool_initial" ] && [ "${pool_initial%/}" != "${pool_live%/}" ]; then
      echo "storage: pool 'default' source = $pool_initial (Incus records it as '$pool_live')"
    else
      echo "storage: pool 'default' source = $pool_live"
    fi
  else
    echo "storage: pool 'default' source = <none> — loop-backed under /var/lib/incus, i.e." \
         "on the root filesystem; BOX_STORAGE_SOURCE places a FRESH host's pool elsewhere (#180)"
  fi
fi

# On every run, for one that was cut short, and for a pool that was enlarged since. One
# that is not there is for the end: box's firewall does not wait for it.
away=""; [[ "$(incus storage show default 2>/dev/null </dev/null)" != *$'\nstatus: Unavailable'* ]] || away=1
[ -n "$away" ] || pool_reserve default || { echo "ERROR: the pool 'default' is not reserved in full (see above), so it could fill this host's disk." >&2; exit 1; }

# Incus loads its own rules, boxnet's NAT among them, when it starts and not again. So
# after something removed every rule on the host, only a start of it brings them back:
# it skips a change of the network that changes nothing (#312).
if ip link show boxnet >/dev/null 2>&1 && ! nft list chain inet incus pstrt.boxnet >/dev/null 2>&1; then
  echo "incus: its firewall rules are gone; restarting it to load them again (boxes keep running; open sessions of granted users end)"
  systemctl restart incus
  # boxnet can lose a race for its address at that start (#314).
  if ! nft list chain inet incus pstrt.boxnet >/dev/null 2>&1; then
    echo "ERROR: Incus did not bring boxnet up at this restart. It tries again by itself" >&2
    echo "       within about a minute. Wait for that, then run: box setup-host" >&2
    echo "       When it stays so, this says why: sudo journalctl -u incus -n 50" >&2
    exit 1
  fi
fi

# --- boxnet: the isolated NAT network -----------------------------------------
# One preseed with every key, on every run: it creates the network, or sets what has
# drifted, and does nothing to one that is right (#227). BOX_SUBNET holds what
# choose_subnet decided above.
#
# The address is the one key with a condition, because a new one RENUMBERS the bridge:
# every attached box holds a lease on the old subnet, and the gateway moves out from
# under it, the shape of #80's blackouts. So with something attached it is left out,
# which leaves it as it is, and the drift is named. An answer that Incus does not give
# counts as something attached.
address="ipv4.address: $BOX_GW/24"
if incus network show boxnet >/dev/null 2>&1; then
  have_addr="$(incus network get boxnet ipv4.address 2>/dev/null || true)"
  if [ "$have_addr" != "$BOX_GW/24" ]; then
    boxnet_show="$(incus network show boxnet 2>/dev/null || true)"
    attached="$(used_by_instances "$boxnet_show")"
    if [ -n "$boxnet_show" ] && [ -z "$attached" ]; then
      echo "boxnet: ipv4.address converges ${have_addr:-<unset>} -> $BOX_GW/24 (nothing attached)"
    else
      address=""
      BOXNET_IPV4_DRIFT="${have_addr:-<unset>}"
      echo "WARNING: boxnet's ipv4.address is $BOXNET_IPV4_DRIFT, and the contract for" >&2
      if [ -z "$boxnet_show" ]; then
        echo "         this subnet is $BOX_GW/24 — but 'incus network show boxnet' answered" >&2
        echo "         nothing, so what is attached to the bridge is unknown. Converging" >&2
        echo "         RENUMBERS it, so the address was not changed. Check the daemon and re-run." >&2
      else
        echo "         this subnet is $BOX_GW/24. Converging it RENUMBERS the bridge, and" >&2
        echo "         these instances are attached to it:" >&2
        printf '%s\n' "$attached" | sed 's/^/           /' >&2
        echo "         The address was not changed. Stop them, then converge it — either by" >&2
        echo "         re-running 'box setup-host' with nothing attached, or by hand:" >&2
        echo "           incus network set boxnet ipv4.address=$BOX_GW/24" >&2
      fi
    fi
  fi
fi

# ipv6.address=none: IPv6 is a path less to reason about. That is a contract, not a
# default.
#
# A box must not be able to ENUMERATE its siblings, either, and that takes two settings:
# dns.mode=none keeps Incus from making a DNS name for each instance, and
# dhcp-ignore-names keeps dnsmasq from making one of the name that each box sends with
# its DHCP request (#347). Public names are unaffected. no-hosts: nothing of the host's
# /etc/hosts, where names of its networks stand. no-ident: no answers about dnsmasq
# itself, whose counters tell what the other boxes do.
#
# raw.dnsmasq: a box's resolver must not be a function of the host's VPN posture (#33).
# The bridge's dnsmasq forwards to whatever sits in the HOST's /etc/resolv.conf
# at that moment. On a Tailscale/VPN host that is MagicDNS: box DNS flaps with
# the tailnet (this is what killed cold mints), and tailnet peer names and
# split-DNS zones RESOLVE from inside a box. no-resolv detaches dnsmasq from the
# host's resolver entirely; server= pins a stable public upstream. The bridge has no key
# of its own for that. BOX_DNS="ip ip…" names others, and a later run without it keeps
# what is there, as with the subnet and the pool (#355).
if [ "${#dns[@]}" -eq 0 ] && incus network show boxnet >/dev/null 2>&1; then
  have="$(incus network get boxnet raw.dnsmasq | dns_servers)"
  mapfile -t dns < <(printf '%s' "$have")
  have="${dns[*]}"
  case "$have" in ""|"1.1.1.1 8.8.8.8") ;; *) echo "boxnet: keeps its DNS servers: $have (the defaults: BOX_DNS=\"1.1.1.1 8.8.8.8\" box setup-host)" ;; esac
fi
network_input="networks:
- name: boxnet
  type: bridge
  config:
    ${address:-# ipv4.address: left as it is}
    ipv4.nat: \"true\"
    ipv6.address: none
    dns.mode: none
    raw.dnsmasq: |-
      no-resolv
      dhcp-ignore-names
      no-hosts
      no-ident
$([ "${#dns[@]}" -gt 0 ] || dns=(1.1.1.1 8.8.8.8); printf '      server=%s\n' "${dns[@]}")"
network_try boxnet incus admin init --preseed

# --- Beside other firewalls ---------------------------------------------------
# UFW and Docker drop what they do not know, and with it all that boxes send. UFW gets
# two rules, which it keeps itself, also while it is off: they apply once it is turned
# on. They let everything through that box's own rules let through, and a packet has to
# pass both. 'prepend', to stand above an operator's own denies, of port 53 for one.
if command -v ufw >/dev/null; then
  ufw_ok=1
  ufw prepend allow in on boxnet comment box || ufw_ok=""
  ufw route allow in on boxnet comment box || ufw_ok=""
  if [ -z "$ufw_ok" ]; then
    # Read into a variable, and not through a pipe (#102).
    ufw_status="$(ufw status 2>/dev/null || true)"
    echo "ERROR: UFW did not take box's two rules (see above). While it is active, boxes" >&2
    echo "       have no DNS and no internet. Once it works, run this again." >&2
    [[ "$ufw_status" != *"Status: active"* ]] || exit 1
  fi
fi
# Docker's come back with each start of it. One that runs already is not restarted.
box-firewall --docker ||
  { echo "ERROR: Docker's firewall did not take box's two rules (see above)." >&2; exit 1; }

# incus-user is what serves the restricted tier (box grant). The incus package
# ships it; enabling it here makes the host tier-ready, and costs a host that
# never grants anyone nothing. Failure is a NOTE, not an error: the admin tier
# does not depend on it.
systemctl is-enabled --quiet incus-user.socket 2>/dev/null || echo "enabled incus-user.socket" | record
systemctl enable --now incus-user.socket 2>/dev/null \
  || echo "NOTE: could not enable incus-user.socket — 'box grant' (the restricted tier) needs it; this Incus may not ship incus-user (#74)." >&2

# Profile — box-profile, the placement contract: the isolated NIC and the root
# disk. Resources are stamped per-instance at mint time.
if ! incus --project default profile show box-profile >/dev/null 2>&1; then
  incus --project default profile create box-profile </dev/null   # it reads one that is open
fi
profile_update default "$(cat "$here/profiles/box-profile.yaml")"

# The limits of the default project (#340). The lock is for all who are in incus-admin.
# A new file would not be the one that a box command holds just now.
[ -e "$DISK_LOCK" ] || install -D -m 660 -g incus-admin /dev/null "$DISK_LOCK"
disk_lock
if disk_load "" && disk_facts="$(disk_sums "")" && err="$(disk_wall 2>&1)"; then echo "disk: Incus refuses what does not fit on the pools"
else
  echo "WARNING: Incus did not take limits for the disks, so what is made with plain incus is not checked:" >&2
  echo "         ${err:-it did not say how much there is}" >&2
fi
disk_unlock

# The one contract key this run deliberately left drifted, restated where it
# will still be on screen: the detection happens ~100 lines of install output
# ago, and a warning that scrolled away is a warning nobody read (#227).
if [ -n "${BOXNET_IPV4_DRIFT:-}" ]; then
  echo "WARNING: boxnet's ipv4.address is still $BOXNET_IPV4_DRIFT, not $BOX_GW/24 —" >&2
  echo "         this run refused to renumber the bridge. See the WARNING further up" >&2
  echo "         for why, and for the single command that converges it." >&2
fi

if [ -n "$away" ]; then
  echo "ERROR: the pool 'default' is not available, so no box can be made or started. The rest of the host is set up." >&2
  echo "       Incus does not find its file or its disk: $(pool_cfg source). Bring that back, and Incus takes it within a minute" >&2
  exit 1
fi
echo "Host ready. Launch with: box new --name <box>$first"
