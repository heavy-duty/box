#!/usr/bin/env bash
# box uninstall --everything (#321): leaves this host as it was before box, Incus
# included. The record (record.sh) says what box changed, and the host says
# what of that is still there. Every step can be run again.
#
#   uninstall.sh [--dry-run [--json]] [--delete-others] [--yes] [--keep-incus]
#
# It asks, and then the work is done by a copy of it in a systemd unit: a lost SSH
# session ends nothing, and it lives on when box's package is gone. The copy is on the
# disk, with the record, so that it can go on after a power cut too.
# Exit: 0 all gone, 1 not (with names), 2 asked wrong, 3 there is something that box
# did not make, and nobody agreed to delete that.
set -euo pipefail

dry=0; json=0; yes=0; keep_incus=0; delete_others=0; work=0; args=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run) dry=1 ;;
    --json) json=1 ;;
    --yes) yes=1 ;;
    --keep-incus) keep_incus=1 ;;
    --delete-others) delete_others=1 ;;
    --work) work=1 ;;   # internal: in the unit
    *) echo "box uninstall --everything: unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done
[ -z "${BOX_YES:-}" ] || yes=1

fail() { echo "box uninstall: $1" >&2; exit "${2:-1}"; }
[ "$json" -eq 0 ] || [ "$dry" -eq 1 ] || fail "--json goes with --dry-run" 2
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=SCRIPTDIR/as-root.sh
. "$here/as-root.sh"
[ ! -e "$here/keep-incus" ] || keep_incus=1   # the copy: as it was begun, also when nobody says it again
as_root "$0" ${BOX_YES:+--yes} ${args[@]+"${args[@]}"}
export LC_ALL=C DEBIAN_FRONTEND=noninteractive
# shellcheck source=SCRIPTDIR/incus.sh
. "$here/incus.sh"
# In the copy: the package takes its record along.
[ ! -e "$here/host-record" ] || BOX_HOST_RECORD="$here/host-record"
# shellcheck source=SCRIPTDIR/record.sh
. "$here/record.sh"
# shellcheck source=SCRIPTDIR/running.sh
. "$here/running.sh"
# shellcheck source=SCRIPTDIR/disk.sh
. "$here/disk.sh"
# shellcheck source=SCRIPTDIR/user-socket.sh
. "$here/user-socket.sh"
run="${BOX_UNINSTALL_RUN:-/run/box-uninstall}"   # the log and how it ended; settable for the tests
var="${BOX_VAR:-/var}"                           # likewise
copy="$var/lib/box-uninstall"
unit=box-uninstall

# --- what is gone, and how to go on ---
gone=(); begun=""   # the steps that are done, and the one at work
declare -A shut_out=()   # by uid, the granted users whose access is closed, and who are still there
[ ! -e "$here/packages" ] || gone+=("some of the packages")
step() { echo; echo "== $1"; begun="$1"; }
finished() { [ -z "$begun" ] || gone+=("$begun"); begun=""; }
so_far() {
  local s=""
  [ "${#gone[@]}" -eq 0 ] || { printf -v s '%s; ' "${gone[@]}"; s="Gone already: ${s%; }."; }
  [ -z "$begun" ] || s+="${s:+ }Perhaps in part: $begun."
  s="${s:-Nothing was removed.}"
  if [ "${#shut_out[@]}" -gt 0 ]; then
    s+=" Locked out already, so that they begin nothing new: ${shut_out[*]}. To let them in again, if this is not to go on:"
    s+="$(printf ' box grant %s;' "${shut_out[@]}")"; s="${s%;}."
  fi
  echo "$s"
}
again() {
  local how="sudo box uninstall --everything"
  type -P box >/dev/null || [ "$work" -eq 0 ] || how="sudo bash $copy/uninstall.sh --work"
  echo "$how$([ "$keep_incus" -eq 0 ] || echo ' --keep-incus')$([ "$delete_others" -eq 0 ] || echo ' --delete-others')"
}

# --- the door ---
# Before Incus's data goes, nobody else may get in any more, root neither: its socket has
# another name then, which only this script knows. What is open is ended by the stop.
door="$var/lib/incus/unix.socket"; shut=""
shut_door() {
  if [ -n "$stays$broken" ] || [ -z "$has_incus" ]; then return 0; fi
  shut=1; mv "$door" "$door.box"; export INCUS_SOCKET="$door.box"
}
open_door() {   # also after a run that was cut short, or that had stopped Incus
  shut=""; unset INCUS_SOCKET
  [ -e "$door" ] || mv "$door.box" "$door" 2>/dev/null || true
  systemctl start incus.socket incus-user.socket 2>/dev/null || true
}
marks=""   # a copy of apt's
trap 'rm -f ${marks:+"$marks"}; [ -z "$shut" ] || open_door' EXIT

# Prints what the unit has said so far and goes on until it ends, then exits as it did.
follow() {
  local pid
  trap 'echo; echo "box uninstall: it goes on without you. To follow it again: sudo box uninstall --everything (or read $run/log)" >&2; exit 130' INT
  pid="$(systemctl show -P MainPID "$unit" 2>/dev/null || true)"
  if [ "${pid:-0}" -gt 0 ]; then tail -n +1 -f --pid="$pid" "$run/log"; else cat "$run/log"; fi
  exit "$(cat "$run/exit" 2>/dev/null || echo 1)"
}
if [ "$work$dry" = 00 ] && systemctl is-active --quiet "$unit" 2>/dev/null; then
  echo "box uninstall: it is running already. This follows it."
  follow
fi

[ -e "$box_record" ] || fail "this host has no record of what box changed ($box_record): it was set up before box 0.12.0, or never. Nothing was changed. Without boxes, box alone goes with: sudo apt purge box"
[ -s "$box_record" ] || fail "$box_record is empty, so nobody can say what of this host is box's. Nothing was changed. Without boxes, box alone goes with: sudo apt purge box"
grep -qx 'format 1' "$box_record" || fail "$box_record is not in a format that this box knows. Nothing was changed."
# The mark stands behind all that says what was here before, so that has not been cut off.
grep -qx apt-began "$box_record" || fail "$box_record is not whole, so nobody can say what of this host is box's. Nothing was changed. Without boxes, box alone goes with: sudo apt purge box"
# What a run that had come to the packages wrote down, whole or not at all. One without its
# last line was lost by the disk, and is never "nothing to remove" (#360).
whole="# whole"
cut_off() { [ -e "$1" ] && [ "$(tail -n 1 "$1")" != "$whole" ]; }
if cut_off "$here/stay" || { [ -e "$here/packages" ] && [ ! -e "$here/stay" ]; }; then
  fail "$here/stay is empty or cut off, so it does not say any more which packages stay. Nothing was changed. To go on, where all goes that box brought, also what you asked apt for since: echo '$whole' | sudo tee $here/stay; $(again)"
elif cut_off "$here/packages"; then
  fail "$here/packages is empty or cut off, so it does not say any more which packages go. Nothing was changed. To go on by what stays, which is known: sudo rm $here/packages; $(again)"
fi

# Taken back by the operator, as that loads the host's driver.
cards="$(bash "$here/gpu.sh" left)" || fail "cannot see whether this host still keeps a card for boxes. Nothing was removed."
if [ -n "$cards" ]; then
  fail "this host still keeps a card for boxes. Take it back first:
  box gpu take ${cards//$'\n'/$'\n'  box gpu take }
       If Incus does not answer: sudo bash $here/gpu.sh release <that address>. Nothing was removed."
fi

stays=""; ! grep -qx incus-was-here "$box_record" || stays=1   # Incus, then
kept="--keep-incus"
# Its data was here, and box brought the daemon for it. That daemon is kept as if asked for.
if [ -n "$stays" ] && grep -qx "package incus-base" "$box_record"; then keep_incus=1; kept="its data was here before box"; fi
[ "$keep_incus" -eq 0 ] || stays=1
# What setup-host gave Incus goes too, but from an Incus that is kept: that one is to
# go on working, and others may have come to use its pool.
given() { [ "$keep_incus" -eq 0 ] && { [ -z "$stays" ] || grep -qx "incus-init $1" "$box_record"; }; }

# --- what goes, what is not box's, and what stays ----------------------------
# Three lists of entries: kind, name, project, bytes, why, with the $S of disk.sh between.
items=(); others=(); keep=()
entry() {   # entry <list> <kind> <name> [project] [bytes] [why]
  local -n list="$1"
  list+=("$2$S$3$S${4:-}$S${5:-}$S${6:-}")
}
lines() { [ "$#" -eq 0 ] || printf '%s\n' "$@"; }
usage() { du -xsB1 -- "$1" 2>/dev/null | cut -f1 || true; }
no_answer() { fail "Incus does not answer, so nobody can say what is in it (see: incus project list). $(so_far)"; }

has_incus=""; broken=""
data=$var/lib/incus/storage-pools
uses=""          # packages that others' things need, in an Incus that stays
loose=()         # bridges of granted users whose project went in a run that was cut short
granted=" "      # the projects of box's users, with spaces around each
bridge_of() { local b="incusbr-$1"; [ "${#b}" -le 15 ] || b="user-$1"; echo "$b"; }   # as in revoke-user.sh

volumes() { ask "storage-pools/$(in_url "$1")/volumes?recursion=1&all-projects=true" type project name config/user.box.disk config/size; }
# The refresh of images that is at work, by its number. Until it is done a new one does not
# say that Incus itself fetched it, and looks like somebody's (#364).
refreshing() {
  disk_get "/1.0/operations?recursion=1&all-projects=true" op | awk -F'\t' '
    { split($2, a, "/"); k = a[1] "/" a[2] }
    a[1] == "running" && a[3] == "description" && $3 ~ /^(Updating|Refreshing) images?$/ { is[k] }
    a[3] == "id" { id[k] = $3 }
    END { for (k in is) print id[k] }'
}
uncached() {   # of $cached, those that are nobody's we know
  local p n tag
  while IFS="$S" read -r p n tag; do
    case "$granted" in *" $p "*) ;; *) [ -z "$n" ] || [ "$tag" = true ] || return 0 ;; esac
  done <<<"$cached"
  return 1
}
images() { ask "images?recursion=1&all-projects=true" project fingerprint cached; }

# The bridge of a user whose project is gone. Their certificate goes after it, and with an
# Incus that stays nobody can say whether box made them (#362).
loose_bridge() {   # loose_bridge <network> <all projects>
  local certs
  [ -z "$stays" ] && [[ "$1" =~ ^(incusbr|user)-([0-9]+)$ ]] || return 1
  [ "$1" = "$(bridge_of "${BASH_REMATCH[2]}")" ] && ! grep -qx "user-${BASH_REMATCH[2]}" <<<"$2" || return 1
  certs="$(ask "certificates?recursion=1" name)" || no_answer
  grep -qx "incus-user-${1#*-}" <<<"$certs"
}

# Everything on an Incus that goes with box; on one that stays, what box made there
# and what of others hangs on that.
read_incus() {
  local projects rows p n tag type pool driver kind owner uid used url at bytes unknown ours max cached
  local -A pools=()
  has_incus=""; broken=""; granted=" "; uses=""; loose=()
  # Without a database it has never run: a setup that was cut short. And when the purge had
  # begun, all this has been asked.
  if [ -n "$stays" ] || [ ! -e "$var/lib/incus/database" ] || [ -e "$here/stay" ]; then unknown=""
  else unknown=1; fi
  if type -P incus >/dev/null; then has_incus=1   # not 'command -v': incus is a function here
  else
    [ -z "$unknown" ] || entry others incus incus "" "$(usage "$var/lib/incus")" "its command is gone, so nobody can say what is in it"
    return 0
  fi
  if ! projects="$([ -n "$unknown$stays" ] || exec 2>/dev/null; ask "projects?recursion=1" name)" || ! grep -qx default <<<"$projects"; then
    [ -z "$stays" ] || no_answer
    broken=1
    [ -z "$unknown" ] || entry others incus incus "" "$(usage "$var/lib/incus")" "it does not answer, so nobody can say what is in it (see: incus project list)"
    return 0
  fi

  # 'box grant' confines a project to boxnet. Not by its box-profile: its user can rename that.
  rows="$(ask "projects?recursion=1" name config/restricted.networks.access)" || no_answer
  while IFS="$S" read -r p n; do
    if [[ "$p" =~ ^user-[0-9]+$ ]] && [ "$n" = boxnet ]; then granted+="$p "; fi
  done <<<"$rows"
  while IFS= read -r p; do
    case "$granted" in *" $p "*)
      uid="${p#user-}"
      entry items grant "$(id -nu "$uid" 2>/dev/null || echo "$uid")" "$p" "" "all of it: boxes, images, volumes, the project"
      continue ;;
    esac
    [ "$p" = default ] || [ -n "$stays" ] || entry others project "$p" "" "" "with everything in it"
  done <<<"$projects"
  if [ -z "$stays" ]; then
    rows="$(ask "profiles?recursion=1&all-projects=true" project name)" || no_answer
    while IFS="$S" read -r p n; do
      case "$granted" in *" $p "*) continue ;; esac
      case "$n" in ""|default|box-profile) ;; *) entry others profile "$n" "$p" ;; esac
    done <<<"$rows"
  fi

  rows="$(ask "storage-pools?recursion=1" name driver config/user.box.grant)" || no_answer
  while IFS="$S" read -r pool driver owner; do
    [ -n "$pool" ] || continue
    pools[$pool]="$owner"
    bytes="$(disk_get "/1.0/storage-pools/$(in_url "$pool")/resources" x 2>/dev/null | sed -n 's|^x\tspace/used\t||p')" || true
    # A 'dir' pool gives the use of the whole file system it is on.
    [ "$driver" != dir ] || bytes="$(usage "$data/$pool")"
    if [ -n "$owner" ]; then entry items pool "$pool" "" "$bytes" "made for $(id -nu "${owner#user-}" 2>/dev/null || echo "$owner") by 'box grant --pool'"
    elif [ "$pool" = default ] && given pool; then
      entry items pool "$pool" "" "$bytes" "all of the boxes and images together"
    elif [ -z "$stays" ]; then entry others pool "$pool" "" "$bytes"
    elif [ "$driver" = btrfs ]; then uses+=" btrfs-progs"
    fi
  done <<<"$rows"

  rows="$(ask "instances?recursion=1&all-projects=true" project name expanded_config/user.box type)" || no_answer
  while IFS="$S" read -r p n tag type; do
    [ -n "$n" ] || continue
    bytes=""
    for pool in "${!pools[@]}"; do
      for kind in containers virtual-machines; do
        at="$data/$pool/$kind/$n"; [ "$p" = default ] || at="$data/$pool/$kind/${p}_$n"
        [ ! -d "$at" ] || bytes="$(usage "$at")"
      done
    done
    case "$granted" in *" $p "*) entry items instance "$n" "$p" "$bytes"; continue ;; esac
    if [ "$p" = default ] && [ -n "$tag" ]; then entry items instance "$n" "$p" "$bytes"
    elif [ -z "$stays" ]; then entry others instance "$n" "$p" "$bytes"
    elif [ "$type" = virtual-machine ]; then uses+=" incus"
    fi
  done <<<"$rows"

  for pool in "${!pools[@]}"; do
    for kind in volume bucket; do
      if [ "$kind" = volume ]; then
        rows="$(volumes "$pool")" || no_answer
      else
        rows="$(ask "storage-pools/$(in_url "$pool")/buckets?recursion=1&all-projects=true" type project name)" || no_answer
      fi
      while IFS="$S" read -r type p n ours max; do
        if [ -z "$n" ] || { [ "$kind" = volume ] && [ "$type" != custom ]; }; then continue; fi
        bytes=""; at="$data/$pool/custom/${p}_$n"
        [ "$kind" = bucket ] || [ ! -d "$at" ] || bytes="$(usage "$at")"
        case "$granted" in
          *" $p "*) entry items "$kind" "$pool/$n" "$p" "$bytes" ;;
          *) # 'box disk give' marks what it makes (#340).
            if [ "$kind" = volume ] && [ "$p" = default ] && [ "$ours" = 1 ]; then
              entry items "$kind" "$pool/$n" "$p" "$bytes" "an extra disk, up to $max bytes"
            else [ -n "$stays" ] || entry others "$kind" "$pool/$n" "$p" "$bytes"
            fi ;;
        esac
      done <<<"$rows"
    done
  done

  rows="$(ask "networks?recursion=1&all-projects=true" project name managed)" || no_answer
  while IFS="$S" read -r p n tag; do
    [ "$tag" = true ] || continue
    for uid in $granted; do [ "$n" != "$(bridge_of "${uid#user-}")" ] || { entry items network "$n" "$p"; continue 2; }; done
    case "$n" in
      boxnet) entry items network "$n" "$p" ;;
      incusbr0) if given network; then entry items network "$n" "$p"; else uses+=" dnsmasq-base"; fi ;;
      *) if loose_bridge "$n" "$projects"; then loose+=("$n"); entry items network "$n" "$p"
         elif [ -z "$stays" ]; then entry others network "$n" "$p"; else uses+=" dnsmasq-base"; fi ;;
    esac
  done <<<"$rows"

  cached="$(images)" || no_answer
  if [ -z "$stays" ] && uncached; then
    for n in $(refreshing); do
      echo "Incus is refreshing its images. This waits for it." >&2
      timeout --foreground -k 5 600 incus query "/1.0/operations/$n/wait?timeout=590" </dev/null >/dev/null 2>&1 || true
    done
    [ -z "$(refreshing)" ] || fail "Incus is still refreshing its images, and before that ends nobody can say which are somebody's. $(so_far) Run this again later: $(again)"
    cached="$(images)" || no_answer
  fi
  if [ -z "$stays" ]; then
    # An image that Incus downloaded for a box is cached; any other was put there.
    while IFS="$S" read -r p n tag; do
      [ -n "$n" ] || continue
      case "$granted" in *" $p "*) continue ;; esac
      if [ "$tag" = true ]; then entry items image "$n" "$p"; else entry others image "$n" "$p"; fi
    done <<<"$cached"
    # What is in its database alone: these go with it, and need no deleting before.
    for kind in acl address-set zone; do
      rows="$(ask "network-${kind}s?recursion=1&all-projects=true" project name)" || no_answer
      while IFS="$S" read -r p n; do
        case "$granted" in *" $p "*) ;; *) [ -z "$n" ] || entry others "network-$kind" "$n" "$p" ;; esac
      done <<<"$rows"
    done
    rows="$(ask "network-integrations?recursion=1" name)" || no_answer
    while IFS= read -r n; do [ -z "$n" ] || entry others network-integration "$n"; done <<<"$rows"
    rows="$(ask "certificates?recursion=1" name fingerprint)" || no_answer
    while IFS="$S" read -r n p; do
      [ -z "$p" ] || [[ "$n" =~ ^incus-user-[0-9]+$ ]] || entry others certificate "${n:-$p}" "" "" "a client that Incus trusts"
    done <<<"$rows"
    rows="$(disk_get /1.0 x)" || no_answer   # a cluster has its address here
    while read -r n; do [ -z "$n" ] || entry others setting "$n" "" "" "of the Incus server"; done <<<"$(sed -n 's/^x\tconfig\/\([^\t]*\)\t.*/\1/p' <<<"$rows")"
  else
    # What of others uses box's network or profile holds them, and so holds box. The same
    # for the pool and bridge that box gave this Incus, but for its own default profile.
    used="$(used_by networks/boxnet; used_by profiles/box-profile
      { ! given pool || used_by storage-pools/default; ! given network || used_by networks/incusbr0; } | grep -vx 'profiles/default')" || true
    while IFS= read -r url; do
      p=default; case "$url" in *\?project=*) p="${url#*\?project=}"; url="${url%%\?*}" ;; esac
      printf -v p %b "${p//%/\\x}"; printf -v url %b "${url//%/\\x}"
      case "$granted" in *" $p "*) continue ;; esac
      case "$url" in
        networks/boxnet|profiles/box-profile|"") continue ;;
        images/*) ! grep -qxF "$p$S${url#*/}${S}true" <<<"$cached" || continue ;;
        storage-pools/default/volumes/custom/*) url="volumes/default/${url##*/}" ;;
        storage-pools/default/buckets/*) url="buckets/default/${url##*/}" ;;
      esac
      kind="${url%%/*}"; n="${url#*/}"
      ! grep -qF "${kind%s}$S$n$S$p$S" <<<"$(lines ${items[@]+"${items[@]}"})" || continue
      entry others "${kind%s}" "$n" "$p" "" "uses box's network, profile or pool"
    done <<<"$(sort -u <<<"$used")"
  fi
}

# --- packages ---
# With what was removed and not purged. But where Incus is kept that is box itself, for its pin.
installed() {
  [ "$#" -gt 0 ] || return 0
  if [ "$keep_incus" -eq 1 ]; then present "$@" | sort -u; return; fi
  { dpkg-query -W -f '${Package} ${db:Status-Status}\n' "$@" 2>/dev/null || true; } | awk '$2 != "not-installed" { print $1 }' | sort -u
}
# What an apt call would take off this host.
simulate() { apt-get -s "$@" || fail "apt cannot say what a removal would do, and says why above. Mend that first. $(by_hand)"; }
would_remove() { simulate "$@" | awk '$1 == "Remv" || $1 == "Purg" { sub(/:.*/, "", $2); print $2 }' | sort -u; }
less() { grep -vxF -f <(printf '%s' "$1") || true; }   # stdin without the lines of $1
packages=()   # the ones to purge
own=""        # of the others, those that own_packages names
not_held() {
  local held
  held="$(apt-mark showhold | grep -xF -f <(lines "$@") | paste -sd' ')" || true
  [ -z "$held" ] || fail "apt is told to hold ${held// /, }, so that cannot go. $(so_far) Take that back first: sudo apt-mark unhold $held"
}
# wanted <packages>: what they need or recommend, "<package> <which of them>", and what that
# does. Not over what was here before box, which got on without: apt recommends gnupg.
wanted() {
  dpkg-query -W -f '${db:Status-Status}\t${Package}\t${Provides}\t${Pre-Depends},${Depends},${Recommends}\n' | sed -n 's/^installed\t//p' | awk -F '\t' -v roots="$*" '
    NR == FNR { if (sub(/^had-package /, "")) had[$1]; next }
    $1 == "box" { next }
    { gsub(/\([^)]*\)|:any| /, ""); need[$1] = $3
      n = split($1 "," $2, a, ","); for (i = 1; i <= n; i++) if (a[i] != "") by[a[i]] = by[a[i]] " " $1 }
    END { n = split(roots, q, " "); for (i = 1; i <= n; i++) who[q[i]] = q[i]
      for (i = 1; i <= n; i++) {
        k = split(need[q[i]], a, /[,|]/)
        for (j = 1; j <= k; j++) { m = split(by[a[j]], b, " ")
          for (l = 1; l <= m; l++) if (!(b[l] in who) && !(b[l] in had)) { who[b[l]] = who[q[i]]; q[++n] = b[l]; print b[l], who[b[l]] } } } }' "$box_record" -
}
# What box brought and somebody has made their own since, "<package> <why>": a unit of it is
# turned on that its scripts leave off, or a file of it under /etc is changed. Its purge
# would take both, and of nftables that is this host's own firewall (#355). Its live rules
# tell nothing: those of UFW and Docker, which need no nft, look like those of a script
# that does. The purge leaves them alone while the unit is off, and the list says that nft goes.
own_packages() {
  local p u f link names ours files=() info="$var/lib/dpkg/info"
  # shellcheck disable=SC2046  # package names
  ours="$(present $(recorded package) | grep -vxE 'box|incus(-.*)?')" || return 0
  for p in $ours; do for f in "$info/$p.list" "$info/$p":*.list; do [ ! -e "$f" ] || files+=("$f"); done; done
  # A line a link: the unit's package, the unit, and the name of the link: of foo@.service that is foo@bar.service.
  names="$(awk -F '\t' 'NF == 2 { link[$2] = $1; next }
    /\/systemd\/system\/[^\/]+$/ { u = $0; sub(/.*\//, "", u); if (u in link) { p = FILENAME; sub(/.*\//, "", p); sub(/(:[^:]*)?\.list$/, "", p); print p, u, link[u] } }' \
    <(find "$box_etc/systemd/system" -type l -printf '%f\t%l\n' 2>/dev/null | sed 's#\t.*/#\t#') ${files[@]+"${files[@]}"})"
  while read -r p u link; do
    if [ -z "$p" ] || recorded enabled | grep -qxF "$link"; then continue; fi
    # Debian's scripts turn a unit on with the first of these alone. Where one is to stay
    # off, the second stands before it.
    f="$(cat "$info/$p.postinst" "$info/$p":*.postinst 2>/dev/null)" || true
    if grep -qF "was-enabled '$u'" <<<"$f" && ! grep -qF "debian-installed '$u'" <<<"$f"; then continue; fi
    echo "$p somebody turned $link on"
  done <<<"$names"
  # shellcheck disable=SC2016,SC2086  # dpkg-query fills it in; package names
  names="$(dpkg-query -W -f '${Package}\n${Conffiles}\n' $ours | awk '/^[^ ]/ { p = $1 } /^ / && NF == 2 { print $2 "  " $1 "\t" p }')"
  { cut -f1 <<<"$names" | md5sum -c --quiet 2>/dev/null || true; } | sed -n 's/: FAILED$//p' |
    awk -F '\t' 'NR == FNR { changed[$0]; next } substr($1, 35) in changed { print $2, "somebody changed " substr($1, 35) }' - <(echo "$names")
}
# box, and of what it brought, that which nothing needs any more. What a person has asked
# apt for since stays, by apt's own marks, and so does what that recommends. By default apt
# would keep all that anything recommends, and that is nearly all of it (#332).
read_packages() {
  local go more p left bytes held="" why opt=(-o APT::AutoRemove::RecommendsImportant=false -o APT::AutoRemove::SuggestsImportant=false)
  # Decided once: a run that goes on after its first removal cannot ask any more.
  own=""; [ -e "$here/stay" ] || own="$(own_packages | awk '!seen[$1]++')"
  # shellcheck disable=SC2046  # package names
  if [ -e "$here/packages" ]; then mapfile -t packages < <(installed $(sed '$d' "$here/packages"))
  elif [ "$keep_incus" -eq 1 ]; then packages=(box); not_held box
  # The list was damaged and is deleted. apt's marks do not tell any more: it drops those of
  # what it is about to remove. What stays is known, and so the rest of the record goes (#360).
  elif [ -e "$here/stay" ]; then mapfile -t packages < <(installed box $(recorded package) | less "$(sed -n "s/^package$S\([^$S]*\).*/\1/p" "$here/stay")")
  else
    # A refused 'apt remove incus' leaves it and its parts marked as asked for. They came with
    # box, so in a copy of the marks they are dependencies again. A package that needs one
    # still keeps it.
    marks="$(mktemp)"; cp "$var/lib/apt/extended_states" "$marks"
    opt+=(-o "Dir::State::extended_states=$marks")
    if [ -z "$stays" ]; then apt-mark "${opt[@]}" auto $(present incus incus-base $(recorded package | grep '^incus-')) >/dev/null
    else
      # shellcheck disable=SC2046,SC2086
      apt-mark "${opt[@]}" manual incus-base $(present incus incus-client incus-extra | less "$(recorded package)") $(present $uses) >/dev/null
    fi
    # shellcheck disable=SC2046
    [ -z "$own" ] || apt-mark "${opt[@]}" manual $(cut -d' ' -f1 <<<"$own") >/dev/null
    # shellcheck disable=SC2046
    held="$(wanted $(apt-mark "${opt[@]}" showmanual | less "$(recorded had-package)" | less box) | awk 'NR == FNR { ours[$1]; next } $1 in ours' <(recorded package) -)"
    # shellcheck disable=SC2046
    [ -z "$held" ] || apt-mark "${opt[@]}" manual $(cut -d' ' -f1 <<<"$held") >/dev/null
    not_held box $([ -n "$stays" ] || echo incus incus-base)
    go="$(would_remove "${opt[@]}" purge --auto-remove box)"; go="$(grep -xF -f <(recorded package) <<<"$go")" || true
    if [ -z "$stays" ] && ! grep -qx incus-base <<<"$go"; then
      left="$(apt-cache rdepends --installed incus incus-base | sed -n 's/^[ |]\{1,\}//p' | grep -vE '^(box|incus.*)$' | sort -u | paste -sd' ')" || true
      fail "Incus cannot go, because another package needs it${left:+: $left}. $(so_far) Remove that first, or use --keep-incus."
    fi
    # What came later, with an update of these, and is of no use without them.
    # shellcheck disable=SC2086  # package names
    more="$(would_remove -o "Dir::State::extended_states=$marks" purge --auto-remove $go | less "$go" | less "$(would_remove autoremove)" | less "$(recorded orphan)")"
    rm -f "$marks"; marks=""
    mapfile -t packages < <(lines "$go" "$more" | grep .)
    not_held "${packages[@]}"
    # shellcheck disable=SC2046
    for p in $(installed $(recorded package) | less "$go"); do
      why="$(sed -n "s/^$p //p" <<<"$own")"
      [ -n "$why" ] || why="$(sed -n "s/^$p \(.*\)/\1 stays, and uses it/p" <<<"$held")"
      entry keep package "$p" "" "" "${why:-something else needs it, or somebody asked apt for it since}"
    done
  fi
  while read -r p bytes; do
    why=""; [ "$p" != nftables ] || why="and with it the command nft. Does a script of yours use that? Keep it first: sudo apt-mark manual nftables"
    entry items package "$p" "" "$((${bytes:-0} * 1024))" "$why"
  done < <([ "${#packages[@]}" -eq 0 ] || dpkg-query -W -f '${Package} ${Installed-Size}\n' "${packages[@]}" 2>/dev/null | sort -u)
}

# --- accounts ---
read_accounts() {
  local kind name file user group lines_
  while read -r user group; do
    [ -n "$user" ] || continue
    [[ " $(id -nG "$user" 2>/dev/null) " != *" $group "* ]] || entry items membership "$user $group"
  done < <(recorded group)
  [ "$keep_incus" -eq 0 ] || return 0
  while read -r kind name; do
    [ -n "$name" ] || continue
    [ "$kind" = user ] && file=passwd || file=group
    grep -q "^$name:" "$box_etc/$file" || continue
    # A package that stays, or came since, may use it too.
    lines_="$(lines ${keep[@]+"${keep[@]}"} | sed -n "s/^package$S\([^$S]*\).*/\1/p")"
    if used_account "$name" "$lines_"; then entry keep "$kind" "$name" "" "" "a package that stays uses it"
    else entry items "$kind" "$name"; fi
  done < <(recorded made-user | sed 's/^/user /'; recorded made-group | sed 's/^/group /'
           cut_short_accounts)
  for kind in $(recorded made-subid); do
    # The size of the range is the one that incus-base gives it.
    name="$(sed -n '/^root:[0-9]*:1000000000$/{p;q}' "$box_etc/$kind" 2>/dev/null)"
    if [ -n "$name" ] && [ -z "$stays" ]; then entry items "$kind" "$name"; fi
  done
}
cut_short_accounts() {   # those of a setup that did not come to noting them
  grep -qx accounts-done "$box_record" || package_accounts ${packages[@]+"${packages[@]}"}
}
used_account() {   # used_account <name> <packages that stay>
  local f pkg
  while IFS= read -r f; do
    pkg="$(dpkg -S "$f" 2>/dev/null | sed 's/[:,].*//;q')"
    case "$f" in */info/*) pkg="$(basename "$f" .postinst)"; pkg="${pkg%%:*}" ;; esac
    grep -qx -- "$pkg" <<<"$(lines ${packages[@]+"${packages[@]}"})" || return 0
  done < <(grep -lsw -- "$1" /usr/lib/sysusers.d/*.conf "$var"/lib/dpkg/info/*.postinst || true)
  grep -qx -- "$1" <<<"$2"
}

# --- kernel settings ---
# Whether something other than Incus passes traffic on: NAT rules, of Docker for one.
forwards() {   # forwards 4|6
  local rules="" t=iptables-save f=ip
  [ "$1" = 4 ] || { t=ip6tables-save; f=ip6; }
  ! command -v nft >/dev/null || rules="$(nft -s list ruleset 2>/dev/null | awk -v f="$f" '
    $1 == "table" { on = ($2 == f || $2 == "inet") && $3 !~ /^(incus|box)$/ } on' || true)"
  ! command -v "$t" >/dev/null || rules+="$("$t" -t nat 2>/dev/null || true)"
  grep -qiE 'masquerade|snat' <<<"$rules"
}
configured() {   # configured <key> <value>: a file of this host asks for it
  local dir all files=("$box_etc/sysctl.conf" "$box_etc/ufw/sysctl.conf")
  for dir in "$box_etc/sysctl.d" /run/sysctl.d /usr/local/lib/sysctl.d /usr/lib/sysctl.d; do files+=("$dir"/*.conf); done
  all="$(for dir in "${files[@]}"; do
    if [ ! -r "$dir" ] || [ "$(basename "$dir")" = 10-incus-inotify.conf ]; then continue; fi   # that one is Incus's
    sed 's/[[:space:]]//g; s/^-//; h; s/=.*//; s|\.|/|g; G; s/\n[^=]*//; s|^net/ipv4/conf/all/forwarding=|net/ipv4/ip_forward=|' "$dir"
  done)"
  grep -qxF -- "$1=$2" <<<"$all"
}
read_sysctls() {
  local key before now why
  [ -z "$stays" ] || return 0
  while read -r key before; do
    [ -n "$key" ] || continue
    now="$(cat "${BOX_PROC_SYS:-/proc/sys}/$key" 2>/dev/null)" || continue
    [ "$now" != "$before" ] || continue
    # Another value than the one Incus sets is somebody else's.
    why="$key=$now"
    case "$why" in */forwarding=1|*/ip_forward=1|*/accept_ra=2|*/accept_redirects=0|*/max_user_instances=1024) ;; *) continue ;; esac
    why=""
    ! configured "$key" "$now" || why="a sysctl file of this host asks for it"
    case "$key" in
      net/ipv4/*) ! { forwards 4 || configured net/ipv4/ip_forward 1; } || why="this host forwards IPv4 for something else (NAT rules, or a sysctl file)" ;;
      net/ipv6/*) ! { forwards 6 || configured net/ipv6/conf/all/forwarding 1; } || why="this host forwards IPv6 for something else (NAT rules, or a sysctl file)" ;;
    esac
    if [ -n "$why" ]; then entry keep sysctl "$key=$now" "" "" "$why"
    else entry items sysctl "$key=$now" "" "" "back to $before"; fi
  done < <(recorded sysctl)
}

# --- files ---
stack_files="$box_etc/apt/preferences.d/box-incus.pref $box_etc/apt/sources.list.d/box-backports.sources"
etc_box="$box_etc/box"
read_files() {
  local f home
  for f in $stack_files; do
    [ -e "$f" ] || continue
    case "$keep_incus$f" in
      1*/apt/*) entry keep file "$f" "" "" "apt gets the updates of this Incus with it" ;;
      *) entry items file "$f" ;;
    esac
  done
  while IFS= read -r f; do entry items file "$f"; done \
    < <(find "$etc_box" '(' -type f -o -type l ')' ! -path "$box_record" 2>/dev/null | sort)
  ! nft list table inet box >/dev/null 2>&1 || entry items firewall "box's nftables tables and its UFW and Docker rules"
  entry items file "$box_record"
  while IFS=: read -r _ _ _ _ _ home _; do
    [ ! -d "$home/.config/incus" ] || entry keep file "$home/.config/incus" "" "" "homes are not touched: settings of the Incus client"
  done < <(sort -t: -u -k6,6 "$box_etc/passwd")
  while IFS= read -r f; do entry keep disk "$f" "" "" "host setup formatted it. What was on it before does not come back"; done < <(recorded disk)
}

read_all() {
  local u
  items=(); others=(); keep=()
  read_incus
  if [ "$keep_incus" -eq 1 ]; then
    entry keep incus incus "" "" "$kept: with its packages, kernel settings, pool 'default', bridge incusbr0 and all that box did not make. It is yours from now on, also to a box that is installed later"
  elif [ -n "$stays" ]; then
    entry keep incus incus "" "" "it was here before box, and so all in it that box did not make. Images in its cache expire by themselves"
  fi
  read_packages; read_accounts; read_sysctls
  for u in $(recorded enabled); do
    ! systemctl is-enabled --quiet "$u" 2>/dev/null || entry items unit "$u" "" "" "is turned off again"
  done
  read_files
}

# --- saying it ----------------------------------------------------------------
str() {   # a JSON string, or null
  local s="$1"
  [ -n "$s" ] || { printf null; return; }
  s="${s//\\/\\\\}"; s="${s//\"/\\\"}"
  printf '"%s"' "${s//[[:cntrl:]]/?}"
}
as_json() {
  local -n l="$1"
  local kind name project bytes why sep=""
  printf '"%s":[' "$1"
  for kind in ${l[@]+"${l[@]}"}; do
    IFS="$S" read -r kind name project bytes why <<<"$kind"
    printf '%s\n {"what":%s,"bytes":%s,"kind":%s,"name":%s,"project":%s,"why":%s}' "$sep" \
      "$(str "$kind $name${project:+ (project $project)}")" "${bytes:-null}" "$(str "$kind")" "$(str "$name")" "$(str "$project")" "$(str "$why")"
    sep=,
  done
  printf ']'
}
size() { numfmt --to=iec-i --suffix=B --format=%.1f "$1"; }
as_text() {   # packages and kernel settings together, as there are many
  local -n l="$1"
  local kind name project bytes why names="" total=0 count=0 settings=""
  for kind in ${l[@]+"${l[@]}"}; do
    IFS="$S" read -r kind name project bytes why <<<"$kind"
    if [ "$kind" = package ] && [ -z "$why" ]; then
      names+="$name "; total=$((total + ${bytes:-0})); count=$((count + 1)); continue
    fi
    if [ "$kind" = sysctl ] && [ "$1" = items ]; then settings+="$name ($why), "; continue; fi
    printf '  %s %s%s%s%s\n' "$kind" "$(plain "$name")" "${project:+ (project $project)}" "${bytes:+, $(size "$bytes")}" "${why:+: $why}"
  done
  [ -z "$settings" ] || printf '  kernel settings that Incus changed:\n%s\n' "$(fold -sw 90 <<<"${settings%, }" | sed 's/^/    /')"
  [ -z "$names" ] || printf '  %s packages, %s:\n%s\n' "$count" "$(size "$total")" "$(fold -sw 90 <<<"$names" | sed 's/^/    /')"
}

# --- the work -------------------------------------------------------------------
drop() {   # drop <kind> <name> <project>: one thing that box did not make
  local p=(--project "${3:-default}")
  echo "deleting $1 $(plain "$2")${3:+ (project $3)}"
  case "$1" in
    project) delete_project "$(in_url "$2")" ;;
    instance) incus "${p[@]}" delete -f "$2" ;;
    volume) incus "${p[@]}" storage volume delete "${2%%/*}" "${2#*/}" ;;
    bucket) incus "${p[@]}" storage bucket delete "${2%%/*}" "${2#*/}" ;;
    pool) incus storage delete "$2" ;;
    image|profile|network) incus "${p[@]}" "$1" delete "$2" ;;
    *) return 1 ;;
  esac
}
# Users before what they use. What is in a project that goes went with it.
drop_others() {   # exit 1 when something was not deleted
  local want e kind name project rc=0 went=" "
  for want in project instance profile volume bucket image network pool; do
    for e in ${others[@]+"${others[@]}"}; do
      IFS="$S" read -r kind name project _ <<<"$e"
      [ "$kind" = "$want" ] || continue
      case "$went" in *" ${project:--} "*) continue ;; esac
      drop "$kind" "$name" "$project" || { rc=1; continue; }
      [ "$kind" != project ] || went+="$name "
    done
  done
  return "$rc"
}

revoke_users() {
  local p user uid units opts list bridge fp name pool owner
  for p in $granted; do
    uid="${p#user-}"; user="$(id -nu "$uid" 2>/dev/null || true)"
    if [ -z "$user" ]; then   # revoke needs the account, and it is gone
      echo "the account $uid is gone; deleting its project"
      drop project "$p" ""
      bridge="$(bridge_of "$uid")"
      list="$(incus network show "$bridge" 2>/dev/null </dev/null)" || true
      if [[ "$list" == *$'\nmanaged: false'* ]]; then   # half made in a power cut, as in revoke-user.sh
        pkill -f "^dnsmasq .*--interface=$bridge " || true
        ip link delete "$bridge" || stuck "The bridge $bridge was not deleted."
      elif [ -n "$list" ]; then
        incus network delete "$bridge" || stuck "The bridge $bridge was not deleted, and Incus says why above."
      fi
      list="$(ask "certificates?recursion=1" name fingerprint)"
      while IFS="$S" read -r name fp; do [ "$name" != "incus-user-$uid" ] || incus config trust remove "$fp"; done <<<"$list"
      continue
    fi
    opts=(--purge)
    if [ "$(incus project get "$p" user.box.service)" = true ]; then
      # Stopped and not killed: a service takes back what it registered elsewhere (#285).
      # shellcheck disable=SC2009  # pgrep cannot print a process's systemd unit
      units="$(ps -o unit= -u "$user" 2>/dev/null | grep -E '\.service$' | grep -v '^user@' | sort -u || true)"
      # shellcheck disable=SC2086
      [ -z "$units" ] || { echo "stopping ${units//$'\n'/ }"; systemctl stop $units; }
    fi
    [ -z "$(incus project get "$p" user.box.pool)" ] || opts+=(--purge-pool)
    BOX_YES=1 BOX_EVERYTHING=1 bash "$here/revoke-user.sh" "$user" "${opts[@]}" || stuck "$user still has what 'box grant' made."
    unset "shut_out[$uid]"
  done
  for p in ${loose[@]+"${loose[@]}"}; do drop network "$p" default || stuck "The bridge $p was not deleted, and Incus says why above."; done
  # A pool whose project went in a run that was cut short.
  list="$(ask "storage-pools?recursion=1" name config/user.box.grant)"
  while IFS="$S" read -r pool owner; do [ -z "$owner" ] || drop_pool "$pool"; done <<<"$list"
}
# A power cut can take a new volume that Incus lists. A plain, empty directory stands in its
# place then, and with that Incus can delete neither it nor its project (#362). In btrfs the
# root of each subvolume has the number 256, and nothing else has.
mounted_in() { A="$(readlink -f "$1")" awk 'BEGIN { at = ENVIRON["A"]; gsub(/ /, "\\040", at) } $5 == at || index($5, at "/") == 1 { is = 1 } END { exit !is }' "${BOX_MOUNTINFO:-/proc/self/mountinfo}"; }
drop_lost() {
  local pools pool driver owner list type p n ours at used
  pools="$(ask "storage-pools?recursion=1" name driver config/user.box.grant)"
  while IFS="$S" read -r pool driver owner; do
    [ "$driver" = btrfs ] || continue
    list="$(volumes "$pool")"
    while IFS="$S" read -r type p n ours _; do
      at="$data/$pool/custom/${p}_$n"
      if [ "$type" != custom ] || [ ! -d "$at" ] || [ -L "$at" ]; then continue; fi
      case "$delete_others$granted" in 1*|*" $p "*) ;; *) [ "$p$ours" = default1 ] || continue ;; esac
      [ "$(stat -f -c %T "$at")" = btrfs ] && [ "$(stat -c %i "$at")" != 256 ] || continue
      if rmdir "$at" 2>/dev/null; then echo "the volume $(plain "$pool/$n") was lost in a power cut; its empty directory is gone"; continue; fi
      # A box has written there since (#364). Only on a pool that box made: another one may be
      # laid out in ways of its own.
      if [ -z "$owner" ] && ! { [ "$pool" = default ] && given pool; }; then
        echo "the volume $(plain "$pool/$n") was lost in a power cut, and there are files in the plain folder in its place. box did not make that pool, so it leaves them. If nobody needs them: sudo rm -rI --one-file-system $(printf %q "$at")" >&2
        continue
      fi
      # The boxes that write there go in a moment, with it.
      used="$(used_by "storage-pools/$(in_url "$pool")/volumes/custom/$(in_url "$n")?project=$(in_url "$p")" | sed -n 's|^instances/\([^/?]*\).*|\1|p')" || true
      for type in $used; do incus --project "$p" stop -f "$type" 2>/dev/null || true; done
      if mounted_in "$at"; then echo "something is mounted in $(printf %q "$at"), so that folder stays" >&2; continue; fi
      gone+=("the lost volume $(plain "$pool/$n")")
      rm -rf --one-file-system -- "$at" && echo "the volume $(plain "$pool/$n") was lost in a power cut; the plain folder in its place is gone, with what was in it" || true
    done <<<"$list"
  done <<<"$pools"
}
drop_pool() {   # with the images that Incus keeps on it
  local list type fp
  list="$(volumes "$1")"
  while IFS="$S" read -r type _ fp _; do
    [ "$type" != image ] || incus storage volume delete "$1" "image/$fp" >/dev/null 2>&1 || true
  done <<<"$list"
  drop_limits "$1" || stuck "A limit on the pool '$1' was not taken off."
  incus storage delete "$1" || stuck "The pool '$1' was not deleted, and Incus says why above."
}

# What box gave an Incus that goes, or, on one that stays, what the record names. The
# pool goes through Incus, as it may be on another disk or path (BOX_STORAGE_SOURCE).
drop_init() {
  local list pools pool type p n ours
  # The extra disks of 'box disk give' (#340).
  pools="$(ask "storage-pools?recursion=1" name)"
  while IFS= read -r pool; do
    [ -n "$pool" ] || continue
    list="$(volumes "$pool")"
    while IFS="$S" read -r type p n ours _; do
      [ "$type$p$ours" != customdefault1 ] || drop volume "$pool/$n" default || stuck "The disk '$n' was not deleted, and Incus says why above."
    done <<<"$list"
  done <<<"$pools"
  if [ -z "$stays" ]; then   # what Incus downloaded, and not what somebody put there
    list="$(images)"
    while IFS="$S" read -r p n ours; do
      [ "$p$ours" != defaulttrue ] || incus image delete "$n" || stuck "An image was not deleted, and Incus says why above."
    done <<<"$list"
  elif given pool; then
    list="$(used_by storage-pools/default | grep -vE '^(images/|profiles/default$)' || true)"
    [ -z "$list" ] || fail "the pool 'default' that box made is used by others now, so it stays:
${list}
       Move that to another pool, or delete it, then run this again."
    list="$(volumes default)"
    while IFS="$S" read -r type _ n _; do [ "$type" != image ] || incus image delete "$n" || true; done <<<"$list"
  fi
  if given profile; then
    list="$(incus profile device list default)"
    for n in $list; do
      case "$stays$n" in 1root|1eth0|[!1]*) incus profile device remove default "$n" || stuck "The profile 'default' still has '$n', and Incus says why above." ;; esac
    done
  fi
  if given network; then
    ! incus network show incusbr0 >/dev/null 2>&1 || incus network delete incusbr0 || stuck "The bridge incusbr0 was not deleted, and Incus says why above."
  fi
  if given pool; then
    ! incus storage show default >/dev/null 2>&1 || incus storage delete default || stuck "The pool 'default' was not deleted, and Incus says why above."
  fi
}

stop_units() {
  local u list=()
  for u in "$@"; do ! systemctl cat "$u" >/dev/null 2>&1 || list+=("$u"); done
  [ "${#list[@]}" -eq 0 ] || systemctl stop "${list[@]}"
}
# The running containers, as "ours|unclear <cgroup>". A plain LXC names its cgroups as Incus
# does, by the container, and of two with one name the second gets a '-1' (#365). What tells
# them apart is the monitor of each, a process that has the folder of its containers in its
# command line, and whose child is the container.
cgroups="${BOX_CGROUP:-/sys/fs/cgroup}"
containers() {
  local proc="${BOX_PROC:-/proc}" m g pids pid children child whose seen=" " name
  for m in "$cgroups"/lxc.monitor.*; do
    [ -e "$m/cgroup.procs" ] || continue
    whose=""
    pids="$(cat "$m/cgroup.procs" 2>/dev/null)" || true
    for pid in $pids; do
      case " $(tr '\0' ' ' 2>/dev/null < "$proc/$pid/cmdline") " in *" $var/lib/incus/containers "*) whose=ours ;; esac
      children="$(cat "$proc/$pid/task/$pid/children" 2>/dev/null)" || true
      for child in $children; do
        g="$(sed -n 's|^0::/\(lxc\.payload\.[^/]*\).*|\1|p' "$proc/$child/cgroup" 2>/dev/null)" || true
        [ -n "$g" ] || continue
        seen+="$g "; [ -z "$whose" ] || echo "ours $g"
      done
    done
    [ -z "$whose" ] || echo "ours ${m##*/}"
  done
  # One whose monitor is dead. Of one that was killed the cgroup stays, with nothing in it.
  for g in "$cgroups"/lxc.payload.*; do
    grep -qsx "populated 1" "$g/cgroup.events" || continue
    g="${g##*/}"; name="${g#lxc.payload.}"
    case "$seen" in *" $g "*) continue ;; esac
    if [ -L "$var/lib/incus/containers/$name" ] || [ -L "$var/lib/incus/containers/${name%-[0-9]*}" ]; then echo "unclear $g"; fi
  done
}
# An Incus that does not answer is not asked: its processes end, its mounts and
# bridges go, and its packages take the data with them.
kill_incus() {
  local g m list
  stop_units incus.socket incus-user.socket || true
  systemctl kill --kill-whom=all -s KILL incus.service incus-user.service 2>/dev/null || true
  # All of them end by themselves in that moment, too.
  list="$(containers)"
  while read -r m g; do [ "$m" != ours ] || { echo 1 > "$cgroups/$g/cgroup.kill"; } 2>/dev/null || true; done <<<"$list"
  while read -r m g; do
    [ "$m" != unclear ] || echo "the container in $cgroups/$g may be one of Incus, or of a plain LXC: nothing says whose it is, so it runs on. To end it: echo 1 | sudo tee $cgroups/$g/cgroup.kill" >&2
  done <<<"$list"
  stop_units incus-startup.service incus-user.service incus.service || true
  while IFS= read -r m; do umount -l "$m" || true; done \
    < <(awk -v at="$var/lib/incus/" 'index($2, at) == 1 { print $2 }' "${BOX_MOUNTS:-/proc/self/mounts}" | sort -r)
  # By name, and with the folder that Incus keeps for each of its networks: 'user-7' may be
  # a bridge of somebody else.
  for m in $(ip -o link show type bridge | sed -n 's/^[0-9]*: \([^:@]*\).*/\1/p' | grep -xE 'boxnet|incusbr0|incusbr-[0-9]+|user-[0-9]+' || true); do
    [ ! -d "$var/lib/incus/networks/$m" ] || ip link delete "$m"
  done
}

# An update of Incus that is at work, the nightly one or by hand, ends as soon as an
# install that has begun is done, and the stop waits for that (#323).
stop_updates() { stop_units box-incus-update.timer box-incus-update.service box-updates-now.service; }

# The packages that go are written down. What stays of the others is asked for by name from
# now on, or the next 'apt autoremove' takes it.
decided() {
  # shellcheck disable=SC2046,SC2086
  { [ -z "$stays" ] || present incus-base $([ "$keep_incus" -eq 0 ] || echo incus) $uses | awk 'NR == FNR { ours[$1]; next } $1 in ours' <(recorded package) -
    cut -d' ' -f1 <<<"$own"; } | xargs -r apt-mark manual >/dev/null
  # After the purge nobody can say any more which packages stay, and why.
  [ -e "$copy/stay" ] || { lines ${keep[@]+"${keep[@]}"} | sed -n "/^package$S/p"; echo "$whole"; } | settle "$copy/stay"
  { lines ${packages[@]+"${packages[@]}"}; echo "$whole"; } | settle "$copy/packages"
}

purge_packages() {
  local disabled="" verb=purge new
  # Its purge deletes all that is in Incus.
  [ -z "$stays" ] || ! grep -qx incus-base <<<"$(lines ${packages[@]+"${packages[@]}"})" || fail "Incus is to stay, and its package was about to go. That is a fault in box. Nothing more was removed."
  [ "$keep_incus" -eq 0 ] || verb=remove   # its source and pin stay, for the updates of Incus
  if [ -z "$stays" ]; then
    shut=1   # whatever ends this halfway, the next run needs an Incus that answers
    stop_units incus-startup.service incus-user.service incus-user.socket incus.service incus.socket \
      || fail "Incus did not stop, so it stays installed. $(so_far) Run this again: $(again)"
    # The one place where a last request can still have left something: on the disk. With
    # --delete-others and an Incus that did not answer, that was agreed to.
    if [ "$delete_others" -eq 0 ] || { [ -n "$has_incus" ] && [ -z "$broken" ]; }; then
      new="$(find "$var/lib/incus/storage-pools" "$var/lib/incus/images" -mindepth 1 -maxdepth 1 2>/dev/null)" || true
      if [ -n "$new" ]; then
        rm -f "$copy/packages" "$copy/stay"
        fail "somebody made this in Incus while this ran, and it stays: ${new//$'\n'/ }
       $(so_far) To see it, and go on: $(again)"
      fi
    fi
    # Its package leaves it running, and mounted.
    ! grep -qx lxcfs <<<"$(lines ${packages[@]+"${packages[@]}"})" || stop_units lxcfs.service
  fi
  [ ! -d "$box_etc/apparmor.d/disable" ] || disabled=1   # purges take this directory of apparmor's along when it is empty
  if [ "${#packages[@]}" -gt 0 ]; then
    # force-remove-reinstreq is for a package that a power cut left half unpacked. The hook
    # is asked when apt has its lock: a package that came since and needs one of these ends it.
    apt-get -o DPkg::Lock::Timeout=300 -o Dpkg::Options::=--force-remove-reinstreq -o APT::Get::AutomaticRemove=false \
      -o DPkg::Tools::Options::awk::Version=2 \
      -o "DPkg::Pre-Install-Pkgs::=awk 'NR == FNR { ours[\$1]; next } \$NF == \"**REMOVE**\" && !(\$1 in ours) { print \"box did not bring \" \$1 \", and it needs one of these packages\"; bad = 1 } END { exit bad }' '$copy/packages' - >&2" \
      "$verb" -y "${packages[@]}" || fail "apt did not remove the packages, and says why above. $(so_far) Run this again: $(again)"
  fi
  [ -z "$disabled" ] || mkdir -p "$box_etc/apparmor.d/disable"
  shut=""
  if [ -z "$stays" ]; then
    rmdir "$var/lib/lxcfs" 2>/dev/null || true
  fi
  # Debian's lxcfs ends with 1 when it is stopped. systemd remembers that of a unit that is
  # gone, and calls the host degraded.
  for disabled in lxcfs box-firewall box-incus-update box-updates-now incus incus-user incus-startup; do
    systemctl cat "$disabled.service" >/dev/null 2>&1 || systemctl reset-failed "$disabled.service" 2>/dev/null || true
  done
  for disabled in $(recorded made-dir); do rmdir "$disabled" 2>/dev/null || true; done
}

take_back() {   # memberships, accounts, kernel settings, units: what the lists say
  local e kind name why sys="${BOX_PROC_SYS:-/proc/sys}"
  local -A want=()
  for e in ${items[@]+"${items[@]}"}; do
    IFS="$S" read -r kind name _ _ why <<<"$e"
    case "$kind" in
      membership) echo "group: ${name% *} leaves ${name#* }"; gpasswd -d "${name% *}" "${name#* }" >/dev/null || true ;;
      user) echo "user: $name"; userdel "$name" || true ;;
      group) ! grep -q "^$name:" "$box_etc/group" || { echo "group: $name"; groupdel "$name" || true; } ;;
      subuid|subgid)
        # Not usermod, which refuses while root has a process.
        echo "$kind: $name"; sed -i "/^$name\$/d" "$box_etc/$kind" ;;
      sysctl) echo "$name: $why"; want["${name%=*}"]="${why#back to }" ;;
      unit) systemctl disable --now "$name" || true ;;
    esac
  done
  # Writing ip_forward changes others, accept_redirects for one, also where that
  # was not to change. So all are read first, and set to what they should be.
  while read -r kind _; do
    [ -z "$kind" ] || [ -n "${want[$kind]:-}" ] || want["$kind"]="$(cat "$sys/$kind" 2>/dev/null || true)"
  done < <(recorded sysctl)
  while read -r kind _; do
    if [ -z "$kind" ] || [ -z "${want[$kind]}" ]; then continue; fi
    [ "$(cat "$sys/$kind" 2>/dev/null || true)" = "${want[$kind]}" ] || echo "${want[$kind]}" > "$sys/$kind" || true
  done < <(recorded sysctl; recorded sysctl)
}

# Looks once more, before what is deleted next: others may have made something meanwhile.
look() {
  items=(); others=(); read_incus
  if [ "${#others[@]}" -eq 0 ]; then return 0; fi
  [ "$delete_others" -eq 1 ] || refuse_others
  drop_others || fail "not everything that box did not make was deleted. Incus says why above. $(so_far) Run this again: $(again)"
}
# A task in a box or with its files, an import say, holds the pool, and goes on when its
# client is gone. A session ends with its box, and what names no box is Incus's own upkeep.
# Of an Incus that stays, tasks of others are no matter.
at_work() {
  if [ -z "$has_incus" ] || [ -n "$broken$stays" ]; then return 0; fi
  running | grep -E ': |^the file of |^(Creating|Downloading|Restoring|Copying|Moving|Migrating) ' || true
}
work_text() {
  local now
  echo "Incus is still at work, and what it works on cannot be deleted before that ends:"
  while IFS= read -r now; do echo "  $(plain "$now")"; done <<<"$1"
}
refuse_work() {   # refuse_work [<the work>]
  local now
  now="${1-$(at_work)}"
  [ -z "$now" ] || fail "$(work_text "$now")
       $(so_far) $(wait_text "$now") Then: $(again)"
}
wait_text() {   # wait_text <the work>
  local now p user who=()
  echo -n "Wait for it to end (see: incus operation list --all-projects)."
  while IFS= read -r now; do
    case "$now" in *"Backing up "*|"the file of "*) ;; *) continue ;; esac
    user=-
    p="${now#* (project }"; p="${p%%)*}"
    case "$users" in *" $p "*) user="$(id -nu "${p#user-}" 2>/dev/null || echo -)" ;; esac
    case " ${who[*]-} " in *" $user "*) ;; *) who+=("$user") ;; esac
  done <<<"$1"
  [ "${#who[@]}" -eq 0 ] || echo -n " $(how_to_end "${who[@]}")."
}
# A granted user can begin one export after another, and hold this up for ever (#363). So
# their access is closed before the look that counts. A service is not locked out: it needs
# Incus to end well, and an admin can stop it (#285).
users=" "   # the projects of those that are locked out, with spaces around each
find_users() {
  local p is
  users=" "
  for p in $granted; do
    is="$(incus project get "$p" user.box.service)" || no_answer
    [ "$is" = true ] || users+="$p "
  done
}
# Of that work, what no closed door ends: it is in no such user's project. What names no
# project, a file that is open say, can be theirs.
not_theirs() {   # not_theirs <the work>
  local now p
  if [ "$users" = " " ]; then echo "$1"; return; fi
  while IFS= read -r now; do
    [[ "$now" =~ ^[^\ ]+(\ \(project\ ([^\)]*)\))?:\  ]] || continue
    p="${BASH_REMATCH[2]:-default}"
    case "$users" in *" $p "*) ;; *) echo "$now" ;; esac
  done <<<"$1"
}
lock_out() {
  local p uid user
  for p in $users; do
    uid="${p#user-}"; user="$(id -nu "$uid" 2>/dev/null || true)"
    # Not of one in incus-admin, who has another way in.
    if [ -n "$user" ] && [[ " $(id -nG "$user") " != *" incus-admin "* ]]; then shut_out[$uid]="$user"; fi
    set_connect "$uid" no || fail "the access of ${user:-$uid} could not be closed, see why above. $(so_far) Then: $(again)"
    user_cert "$uid" '[]' || echo "WARNING: Incus did not take the certificate of ${user:-$uid} back. A connection of theirs that is open goes on until it ends" >&2
  done
}
stuck() {   # Incus keeps something: because of what others made or run, or for the reason it gave
  items=(); others=(); read_incus
  if [ "${#others[@]}" -gt 0 ] && [ "$delete_others" -eq 0 ]; then refuse_others; fi
  refuse_work
  fail "$1 $(so_far) Run this again: $(again)"
}

everything() {
  local e kind name left=() f
  # Not beside an install or a host setup. Those that come now see this unit, and end.
  for f in install setup; do
    exec {e}>"${BOX_RUN:-/run}/box-$f.lock"
    flock -n "$e" || { echo "An install or a host setup is at work. This waits for it."; flock "$e"; }
  done
  # After a run that was cut short.
  repair_dpkg || fail "$(so_far) $(not_repaired). To go on: $(again)"
  open_door
  read_incus
  if [ "${#others[@]}" -gt 0 ] && [ "$delete_others" -eq 0 ]; then refuse_others; fi
  if [ -n "$has_incus" ] && [ -z "$broken" ]; then
    find_users
    refuse_work "$(not_theirs "$(at_work)")"   # for this nobody has to be locked out
    lock_out
  fi
  refuse_work

  stop_updates || fail "an update of Incus is still at work. $(so_far) Run this again when it is done."

  if [ -n "$broken" ]; then
    step "Incus does not answer: ending it"
    read_packages; decided
    kill_incus
    rm -f "$var/lib/box/stack"
    purge_packages; finished
  elif [ -n "$has_incus" ]; then
    drop_lost
    if [ "$granted" != " " ]; then step "granted users"; fi
    revoke_users; finished
    if [ "${#others[@]}" -gt 0 ]; then step "what box did not make (--delete-others)"; drop_others || true; finished; fi
  fi
  step "boxes and their network"
  # The client can be from before box, and stay. It is not to be asked about an Incus that
  # is purged, or that ends every run (#363).
  if { [ -z "$has_incus" ] || [ -n "$broken" ]; } && [ -z "$(present incus-base)" ]; then e=gone; else e=1; fi
  BOX_EVERYTHING="$e" bash "$here/teardown-host.sh" --yes || stuck "The host stack is not gone."
  finished
  if [ -n "$has_incus" ] && [ -z "$broken" ]; then
    look   # also as a box may have held one of these
    step "Incus: images, pool, bridge"; drop_init; finished
  fi
  step "packages"; begun=""
  shut_door; read_all
  if [ "${#others[@]}" -gt 0 ] && [ "$delete_others" -eq 0 ]; then refuse_others; fi
  decided
  rm -f "$var/lib/box/stack"
  grep -qx accounts-done "$box_record" || { cut_short_accounts | sed 's/^/made-/'; echo accounts-done; } | record
  begun="packages"; purge_packages; finished
  rm -rf "$etc_box"
  step "accounts and kernel settings"; take_back

  # The host itself is asked, and not the steps.
  read_all; mapfile -t -O "${#keep[@]}" keep < <(sed '$d' "$copy/stay")
  for e in ${items[@]+"${items[@]}"}; do
    IFS="$S" read -r kind name _ <<<"$e"
    case "$kind $name" in "file $box_record"|box\ *) continue ;; esac
    left+=("$kind $name")
  done
  if [ -z "$stays" ]; then
    [ -z "$(installed incus-base)" ] || left+=("incus-base")   # its client may be from before box
    for f in "$var"/{lib,log,cache}/incus; do [ ! -e "$f" ] || left+=("$f"); done
  fi
  ! ip link show boxnet >/dev/null 2>&1 || left+=("the bridge boxnet")
  if [ "${#left[@]}" -gt 0 ]; then
    { echo; echo "box uninstall: still there:"; printf '  %s\n' "${left[@]}"
      echo "To go on: sudo bash $copy/uninstall.sh ${args[*]}"; } >&2
    exit 1
  fi

  sync   # all of it, before what a next run would need goes
  rm -rf "$copy"
  echo
  if [ "${#keep[@]}" -gt 0 ]; then echo "Stays:"; as_text keep; fi
  echo "box uninstall: box is gone from this host, with everything it brought."
}

refuse_others() {
  {
    echo "box uninstall: box did not make these, and they would go too:"; as_text others
    echo "$(so_far) Move them away first, or agree to lose them: --delete-others"
    [ "${#gone[@]}$begun" = 0 ] || echo "To go on after that: $(again)"
  } >&2
  exit 3
}

if [ "$work" -eq 1 ]; then everything; exit 0; fi

if [ "$dry" -eq 0 ]; then systemctl start incus.socket incus-user.socket 2>/dev/null || true; fi
read_all
if [ "$json" -eq 1 ]; then
  printf '{'; as_json items; printf ',\n'; as_json others; printf ',\n'; as_json keep; printf '}\n'
  exit 0
fi
echo "Goes:"; as_text items
if [ "${#others[@]}" -gt 0 ]; then echo; echo "Not made by box, and goes only with --delete-others:"; as_text others; fi
if [ "${#keep[@]}" -gt 0 ]; then echo; echo "Stays:"; as_text keep; fi
echo
now="$(at_work)"
[ -z "$now" ] || { find_users; work_text "$now"; echo; }
if [ "$dry" -eq 1 ]; then echo "Nothing was changed (--dry-run)."; exit 0; fi
if [ "${#others[@]}" -gt 0 ] && [ "$delete_others" -eq 0 ]; then refuse_others; fi
[ -z "$(not_theirs "$now")" ] || fail "$(so_far) $(wait_text "$now") Then: $(again)"
[ -z "$now" ] || echo "With a yes the granted users are locked out first, so that they begin nothing new. What is at work by then still has to end."
if [ "$yes" -eq 0 ]; then
  [ -t 0 ] || fail "refusing to run without a terminal to confirm on. --yes (or BOX_YES=1) means yes." 2
  read -rp "Delete all that goes, for good? [y/N] " a || { echo "aborted"; exit 1; }
  case "$a" in y|Y|yes|YES|Yes) ;; *) echo "aborted"; exit 1 ;; esac
fi

# The copy: box's own tree is among what goes. One at a time up to the unit, whose name is
# the lock from then on: a second one that agreed meanwhile would empty the first one's copy.
exec 9>"${BOX_RUN:-/run}/box-uninstall.lock"; flock 9
if systemctl is-active --quiet "$unit" 2>/dev/null; then exec 9>&-; follow; fi   # started while this one asked
[ -e "$box_record" ] || fail "another one has ended meanwhile, and this host's record is gone with it. If that one failed: sudo bash $copy/uninstall.sh --work"
rm -rf "$run" "$copy" "$copy.new"; mkdir -m 0700 "$run" "$copy.new"
cp "$here"/*.sh "$copy.new/"; cp "$box_record" "$copy.new/host-record"; [ "$keep_incus" -eq 0 ] || : > "$copy.new/keep-incus"
sync -f "$copy.new"; mv "$copy.new" "$copy"; sync "${copy%/*}"
: > "$run/log"
args=(--work); [ "$delete_others" -eq 0 ] || args+=(--delete-others)
[ "$keep_incus" -eq 0 ] || args+=(--keep-incus)
systemctl reset-failed "$unit" 2>/dev/null || true
# shellcheck disable=SC2016  # expands in the unit
systemd-run --quiet --unit="$unit" --description="box uninstall --everything" --service-type=exec \
  --setenv=HOME=/root --setenv=BOX_YES=1 -p "StandardOutput=append:$run/log" -p "StandardError=append:$run/log" \
  bash -c 'rc=0; bash "$@" || rc=$?; echo "$rc" > "$0/exit"; exit "$rc"' \
  "$run" "$copy/uninstall.sh" "${args[@]}" \
  || fail "systemd did not start the work. Nothing was removed."
exec 9>&-
echo "This goes on when the connection is lost. Log: $run/log"
echo "After a power cut, when 'box' is gone already: sudo bash $copy/uninstall.sh ${args[*]}"
follow
