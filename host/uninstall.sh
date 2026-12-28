#!/usr/bin/env bash
# box uninstall --everything (#321): leaves this host as it was before box, Incus
# included. setup-host's record (record.sh) says what box changed, and the host says
# what of that is still there. Every step can be run again.
#
#   uninstall.sh [--dry-run [--json]] [--delete-others] [--yes] [--keep-incus] [-- <install root or link>...]
#
# 'box uninstall' runs it, with the paths of box itself. It asks, and then the work
# is done by a copy of it in a systemd unit, so that a lost SSH session ends nothing.
# Exit: 0 all gone, 1 not (with names), 2 asked wrong, 3 there is something that box
# did not make, and nobody agreed to delete that.
set -euo pipefail

dry=0; json=0; yes=0; keep_incus=0; delete_others=0; work=0; own=(); args=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run) dry=1 ;;
    --json) json=1 ;;
    --yes) yes=1 ;;
    --keep-incus) keep_incus=1 ;;
    --delete-others) delete_others=1 ;;
    --work) work=1 ;;   # internal: in the unit
    --) shift; own=("$@"); break ;;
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
as_root "$0" ${BOX_YES:+--yes} ${args[@]+"${args[@]}"}
export LC_ALL=C DEBIAN_FRONTEND=noninteractive
# shellcheck source=SCRIPTDIR/incus.sh
. "$here/incus.sh"
# shellcheck source=SCRIPTDIR/record.sh
. "$here/record.sh"
run="${BOX_UNINSTALL_RUN:-/run/box-uninstall}"   # settable for the tests
var="${BOX_VAR:-/var}"                           # likewise
unit=box-uninstall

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

[ -e "$box_record" ] || fail "this host has no record of what box changed ($box_record): it was set up before box 0.12.0, or never. Nothing was changed. box alone is removed by: box uninstall --all"
grep -qx 'format 1' "$box_record" || fail "$box_record is not in a format that this box knows. Nothing was changed."

# Taken back by the operator, as that loads the host's driver.
if [ -s "$(dirname "$box_record")/gpus" ]; then
  fail "this host still keeps a card for boxes. Take it back first:
$(sed 's/^\([^ ]*\).*/  box gpu take \1/' "$(dirname "$box_record")/gpus")
       If Incus does not answer: sudo bash $here/gpu.sh release <that address>. Nothing was removed."
fi

stays=""; ! grep -qx incus-was-here "$box_record" || stays=1   # Incus, then
[ "$keep_incus" -eq 0 ] || stays=1
# What setup-host gave Incus goes too, but from an Incus that is kept: that one is to
# go on working, and others may have come to use its pool.
given() { [ "$keep_incus" -eq 0 ] && { [ -z "$stays" ] || grep -qx "incus-init $1" "$box_record"; }; }

# --- what goes, what is not box's, and what stays ----------------------------
# Three lists of entries: kind, name, project, bytes, why. The separator is one that
# is no white space, or 'read' would drop empty fields.
S=$'\x1f'
items=(); others=(); keep=()
entry() {   # entry <list> <kind> <name> [project] [bytes] [why]
  local -n list="$1"
  list+=("$2$S$3$S${4:-}$S${5:-}$S${6:-}")
}
lines() { [ "$#" -eq 0 ] || printf '%s\n' "$@"; }
usage() { du -xsB1 -- "$1" 2>/dev/null | cut -f1 || true; }
no_answer() { fail "Incus does not answer, so nobody can say what is in it (see: incus project list). Nothing was removed."; }

has_incus=""; broken=""
data=$var/lib/incus/storage-pools
granted=" "      # the projects of box's users, with spaces around each
bridge_of() { local b="incusbr-$1"; [ "${#b}" -le 15 ] || b="user-$1"; echo "$b"; }   # as in revoke-user.sh

# Everything on an Incus that goes with box; on one that stays, what box made there
# and what of others hangs on that.
read_incus() {
  local projects rows p n tag pool kind owner uid list used url at bytes
  local -A pools=()
  has_incus=""; broken=""; granted=" "
  type -P incus >/dev/null || return 0   # not 'command -v': incus is a function here
  has_incus=1
  if ! projects="$(incus project list -f csv -c n 2>/dev/null)" || ! grep -qE '^default( |$)' <<<"$projects"; then
    [ -z "$stays" ] || no_answer
    broken=1
    # Without a database it has never run: a setup that was cut short.
    [ ! -e "$var/lib/incus/database" ] || entry others incus incus "" "$(usage "$var/lib/incus")" "it does not answer, so nobody can say what is in it (see: incus project list)"
    return 0
  fi
  projects="${projects/ (current)/}"

  # A project that 'box grant' made has box's profile in it.
  rows="$(incus profile list --all-projects -f csv)" || no_answer
  while IFS=, read -r p n _; do
    if [[ "$p" =~ ^user-[0-9]+$ ]] && [ "$n" = box-profile ]; then granted+="$p "; fi
  done <<<"$rows"
  for p in $projects; do
    case "$granted" in *" $p "*)
      uid="${p#user-}"
      entry items grant "$(id -nu "$uid" 2>/dev/null || echo "$uid")" "$p" "" "all of it: boxes, images, volumes, the project"
      continue ;;
    esac
    [ "$p" = default ] || [ -n "$stays" ] || entry others project "$p" "" "" "with everything in it"
  done
  if [ -z "$stays" ]; then
    while IFS=, read -r p n _; do
      case "$granted" in *" $p "*) continue ;; esac
      case "$n" in ""|default|box-profile) ;; *) entry others profile "$n" "$p" ;; esac
    done <<<"$rows"
  fi

  list="$(incus storage list -f csv -c n)" || no_answer
  for pool in $list; do
    owner="$(incus storage get "$pool" user.box.grant)" || no_answer
    pools[$pool]="$owner"
    bytes="$(incus storage info "$pool" --bytes 2>/dev/null | sed -n 's/^ *space used: "\([0-9]*\)"/\1/p' || true)"
    # A 'dir' pool gives the use of the whole file system it is on.
    [ "$(incus storage show "$pool" 2>/dev/null | sed -n 's/^driver: //p')" != dir ] || bytes="$(usage "$data/$pool")"
    if [ -n "$owner" ]; then entry items pool "$pool" "" "$bytes" "made for $owner by 'box grant --pool'"
    elif [ "$pool" = default ] && given pool; then
      entry items pool "$pool" "" "$bytes" "all of the boxes and images together"
    elif [ -z "$stays" ]; then entry others pool "$pool" "" "$bytes"
    fi
  done

  rows="$(incus list --all-projects -f csv -c en,user.box)" || no_answer
  while IFS=, read -r p n tag; do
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
    fi
  done <<<"$rows"

  for pool in "${!pools[@]}"; do
    for kind in volume bucket; do
      if [ "$kind" = volume ]; then
        rows="$(incus storage volume list "$pool" --all-projects -f csv -c etn)" || no_answer
        rows="$(sed -n 's/^\([^,]*\),custom,/\1,/p' <<<"$rows")"
      else
        rows="$(incus storage bucket list "$pool" --all-projects -f csv -c en)" || no_answer
      fi
      while IFS=, read -r p n; do
        [ -n "$n" ] || continue
        bytes=""; at="$data/$pool/custom/${p}_$n"
        [ "$kind" = bucket ] || [ ! -d "$at" ] || bytes="$(usage "$at")"
        case "$granted" in
          *" $p "*) entry items "$kind" "$pool/$n" "$p" "$bytes" ;;
          *) # 'box disk give' marks what it makes (#340).
            if [ "$kind" = volume ] && [ "$p" = default ] && [ "$(incus storage volume get "$pool" "$n" user.box.disk 2>/dev/null </dev/null)" = 1 ]; then
              entry items "$kind" "$pool/$n" "$p" "$bytes" "an extra disk, up to $(incus storage volume get "$pool" "$n" size </dev/null) bytes"
            else [ -n "$stays" ] || entry others "$kind" "$pool/$n" "$p" "$bytes"
            fi ;;
        esac
      done <<<"$rows"
    done
  done

  rows="$(incus network list --all-projects -f csv)" || no_answer
  while IFS=, read -r p n _ tag _; do
    [ "$tag" = YES ] || continue
    for uid in $granted; do [ "$n" != "$(bridge_of "${uid#user-}")" ] || { entry items network "$n" "$p"; continue 2; }; done
    case "$n" in
      boxnet) entry items network "$n" "$p" ;;
      incusbr0) if given network; then entry items network "$n" "$p"; fi ;;
      *) [ -n "$stays" ] || entry others network "$n" "$p" ;;
    esac
  done <<<"$rows"

  if [ -z "$stays" ]; then
    # An image that Incus downloaded for a box is cached; any other was put there.
    for p in $projects; do
      case "$granted" in *" $p "*) continue ;; esac
      list="$(incus --project "$p" image list -f csv -c F)" || no_answer
      for n in $list; do
        rows="$(incus --project "$p" image info "$n")" || no_answer
        if grep -qx 'Cached: yes' <<<"$rows"; then entry items image "$n" "$p"
        else entry others image "$n" "$p"; fi
      done
    done
  else
    # What of others uses box's network or profile holds them, and so holds box.
    used="$(incus network show boxnet 2>/dev/null; incus profile show box-profile 2>/dev/null)" || true
    while IFS= read -r url; do
      p=default; case "$url" in *\?project=*) p="${url#*\?project=}"; url="${url%%\?*}" ;; esac
      case "$granted" in *" $p "*) continue ;; esac
      case "$url" in networks/boxnet|profiles/box-profile|"") continue ;; esac
      kind="${url%%/*}"; n="${url#*/}"
      ! grep -qF "${kind%s}$S$n$S$p$S" <<<"$(lines ${items[@]+"${items[@]}"})" || continue
      entry others "${kind%s}" "$n" "$p" "" "uses box's network or profile"
    done < <(sed -n 's|^ *- /1\.0/||p' <<<"$used" | sort -u)
  fi
}

# --- packages ---
asked=(incus nftables dnsmasq-base btrfs-progs)   # by name, by setup-host
installed() { { dpkg-query -W -f '${Package} ${db:Status-Status}\n' "$@" 2>/dev/null || true; } | awk '$2 != "not-installed" { print $1 }' | sort -u; }
# What an apt call would take off this host.
simulate() { apt-get -s "$@" || fail "apt cannot say what a removal would do, and says why above. Mend that first: sudo dpkg --configure -a; sudo apt-get -f install"; }
would_remove() { simulate "$@" | awk '$1 == "Remv" || $1 == "Purg" { sub(/:.*/, "", $2); print $2 }' | sort -u; }
less() { grep -vxF -f <(printf '%s' "$1") || true; }   # stdin without the lines of $1
packages=()   # the ones to purge
read_packages() {
  local all go hang needs held more why p
  packages=()
  [ "$keep_incus" -eq 0 ] || return 0
  mapfile -t all < <(recorded package)
  [ "${#all[@]}" -gt 0 ] || return 0
  # One that a person has asked apt for since is theirs. An apt that was cut short has
  # marked none as a dependency, so then this cannot be told.
  held=""
  ! grep -qx accounts-done "$box_record" ||
    held="$(apt-mark showmanual "${all[@]}" 2>/dev/null | sed 's/:.*//' | less "$(lines "${asked[@]}")")"
  go="$(installed "${all[@]}" | less "$held")"
  for p in $held; do entry keep package "$p" "" "" "somebody asked apt for it since"; done
  # And one that something else needs would take that along, so it stays.
  while [ -n "$go" ]; do
    # shellcheck disable=SC2046,SC2086  # package names
    hang="$(would_remove purge $go | less "$go")"
    [ -n "$hang" ] || break
    # shellcheck disable=SC2086
    needs="$(apt-cache depends --recurse --installed --no-recommends --no-suggests --no-enhances \
      --no-conflicts --no-breaks --no-replaces $hang 2>/dev/null | sed -n 's/^\([^ <:]*\).*/\1/p' | sort -u)"
    more="$(grep -xF -f <(printf '%s' "$needs") <<<"$go" || true)"
    [ -n "$more" ] || more="$go"
    why="needed by $(head -n 5 <<<"$hang" | paste -sd' ')"
    for p in $more; do entry keep package "$p" "" "" "$why"; done
    go="$(less "$more" <<<"$go")"
  done
  [ -n "$go" ] || return 0
  # What came later, with an update of these, and is of no use without them.
  # shellcheck disable=SC2086
  more="$(would_remove purge --auto-remove $go | less "$go" | less "$(would_remove autoremove)" | less "$(recorded orphan)")"
  mapfile -t packages < <(lines "$go" "$more" | grep .)
  while read -r p why; do
    entry items package "$p" "" "$((${why:-0} * 1024))"
  done < <(dpkg-query -W -f '${Package} ${Installed-Size}\n' "${packages[@]}" 2>/dev/null | sort -u)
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
# Those of a setup that did not come to noting them. An account made by somebody else
# since is new too, so a package that goes must be seen to make it.
cut_short_accounts() {
  local kind name f pkg
  ! grep -qx accounts-done "$box_record" || return 0
  while read -r kind name; do
    for pkg in ${packages[@]+"${packages[@]}"}; do
      for f in "$var/lib/dpkg/info/$pkg.postinst" "$var/lib/dpkg/info/$pkg":*.postinst; do
        if grep -qsE 'adduser|useradd|addgroup|groupadd|systemd-sysusers' "$f" && grep -qw -- "$name" "$f"; then
          echo "$kind $name"; continue 3
        fi
      done
    done
  done < <(new_accounts | sed 's/^made-//')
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
stack_files="$box_etc/apt/preferences.d/box-incus.pref $box_etc/apt/sources.list.d/box-backports.sources
  $box_etc/systemd/system/box-firewall.service $box_etc/systemd/system/incus.service.d/box.conf
  $box_etc/systemd/system/box-incus-update.service $box_etc/systemd/system/box-incus-update.timer
  $box_etc/systemd/system/incus-startup.service.d/box.conf $box_etc/systemd/system/nftables.service.d/box.conf
  $box_etc/systemd/system/docker.service.d/box.conf $box_etc/systemd/system/box-gpu.service
  /usr/local/sbin/box-firewall /usr/local/sbin/box-incus-update /usr/local/sbin/box-gpu $var/lib/box/incus-update $var/lib/systemd/timers/stamp-box-incus-update.timer"
etc_box="$(dirname "$box_record")"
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
  for f in ${own[@]+"${own[@]}"}; do
    if [ -L "$f" ]; then entry items file "$f"; elif [ -e "$f" ]; then entry items box "$f" "" "$(usage "$f")"; fi
  done
  while IFS=: read -r _ _ _ _ _ home _; do
    [ ! -d "$home/.config/incus" ] || entry keep file "$home/.config/incus" "" "" "homes are not touched: settings of the Incus client"
    [ ! -e "$home/.local/share/box" ] || [[ " ${own[*]-} " == *" $home/.local/share/box "* ]] \
      || entry keep file "$home/.local/share/box" "" "" "homes are not touched: a box of that user's own"
  done < <(sort -t: -u -k6,6 "$box_etc/passwd")
  while IFS= read -r f; do entry keep disk "$f" "" "" "host setup formatted it. What was on it before does not come back"; done < <(recorded disk)
}

read_all() {
  local u
  items=(); others=(); keep=()
  read_incus
  if [ "$keep_incus" -eq 1 ]; then
    entry keep incus incus "" "" "--keep-incus: with its packages, kernel settings, pool 'default', bridge incusbr0 and all that box did not make. It is yours from now on, also to a box that is installed later"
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
    printf '  %s %s%s%s%s\n' "$kind" "$name" "${project:+ (project $project)}" "${bytes:+, $(size "$bytes")}" "${why:+: $why}"
  done
  [ -z "$settings" ] || printf '  kernel settings that Incus changed:\n%s\n' "$(fold -sw 90 <<<"${settings%, }" | sed 's/^/    /')"
  [ -z "$names" ] || printf '  %s packages, %s:\n%s\n' "$count" "$(size "$total")" "$(fold -sw 90 <<<"$names" | sed 's/^/    /')"
}

# --- the work -------------------------------------------------------------------
step() { echo; echo "== $1"; }

drop() {   # drop <kind> <name> <project>: one thing that box did not make
  local p=(--project "${3:-default}")
  echo "deleting $1 $2${3:+ (project $3)}"
  case "$1" in
    # 'project delete --force' asks on a terminal.
    project) timeout --foreground -k 5 900 incus query --wait -X DELETE "/1.0/projects/$2?force=1" </dev/null ;;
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
  local want e kind name project rc=0 gone=" "
  for want in project instance profile volume bucket image network pool; do
    for e in ${others[@]+"${others[@]}"}; do
      IFS="$S" read -r kind name project _ <<<"$e"
      [ "$kind" = "$want" ] || continue
      case "$gone" in *" ${project:--} "*) continue ;; esac
      drop "$kind" "$name" "$project" || { rc=1; continue; }
      [ "$kind" != project ] || gone+="$name "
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
      ! incus network show "$bridge" >/dev/null 2>&1 || incus network delete "$bridge"
      list="$(incus config trust list -f csv -c nf)"
      while IFS=, read -r name fp; do [ "$name" != "incus-user-$uid" ] || incus config trust remove "$fp"; done <<<"$list"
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
    BOX_YES=1 bash "$here/revoke-user.sh" "$user" "${opts[@]}" || fail "$user still has what 'box grant' made. Run this again."
  done
  # A pool whose project went in a run that was cut short.
  list="$(incus storage list -f csv -c n)"
  for pool in $list; do
    owner="$(incus storage get "$pool" user.box.grant)"
    [ -z "$owner" ] || drop_pool "$pool"
  done
}
drop_pool() {   # with the images that Incus keeps on it
  local list fp
  list="$(incus storage volume list "$1" --all-projects -f csv -c tn)"
  list="$(sed -n 's/^image,//p' <<<"$list")"
  for fp in $list; do incus storage volume delete "$1" "image/$fp" >/dev/null 2>&1 || true; done
  incus storage delete "$1"
}

# What box gave an Incus that goes, or, on one that stays, what the record names. The
# pool goes through Incus, as it may be on another disk or path (BOX_STORAGE_SOURCE).
drop_init() {
  local list d pool
  # The extra disks of 'box disk give' (#340).
  for pool in $(incus storage list -f csv -c n); do
    list="$(incus storage volume list "$pool" -f csv -c tn | sed -n 's/^custom,//p')"
    for d in $list; do
      [ "$(incus storage volume get "$pool" "$d" user.box.disk)" != 1 ] || drop volume "$pool/$d" default
    done
  done
  if [ -z "$stays" ]; then
    list="$(incus image list -f csv -c F)"
    for d in $list; do incus image delete "$d"; done
  elif given pool; then
    list="$(incus storage show default 2>/dev/null | sed -n 's|^ *- /1\.0/||p' | grep -vE '^(images/|profiles/default$)' || true)"
    [ -z "$list" ] || fail "the pool 'default' that box made is used by others now, so it stays:
${list}
       Move that to another pool, or delete it, then run this again."
    list="$(incus storage volume list default -f csv -c tn | sed -n 's/^image,//p')"
    for d in $list; do incus image delete "$d"; done
  fi
  if given profile; then
    list="$(incus profile device list default)"
    for d in $list; do
      case "$stays$d" in 1root|1eth0|[!1]*) incus profile device remove default "$d" ;; esac
    done
  fi
  if given network; then
    ! incus network show incusbr0 >/dev/null 2>&1 || incus network delete incusbr0
  fi
  if given pool; then
    ! incus storage show default >/dev/null 2>&1 || incus storage delete default
  fi
}

stop_units() {
  local u list=()
  for u in "$@"; do ! systemctl cat "$u" >/dev/null 2>&1 || list+=("$u"); done
  [ "${#list[@]}" -eq 0 ] || systemctl stop "${list[@]}"
}
# An Incus that does not answer is not asked: its processes end, its mounts and
# bridges go, and its packages take the data with them.
kill_incus() {
  local g m
  stop_units incus.socket incus-user.socket || true
  systemctl kill --kill-whom=all -s KILL incus.service incus-user.service 2>/dev/null || true
  for g in /sys/fs/cgroup/lxc.payload.* /sys/fs/cgroup/lxc.monitor.*; do [ ! -e "$g/cgroup.kill" ] || echo 1 > "$g/cgroup.kill"; done
  stop_units incus-startup.service incus-user.service incus.service || true
  while IFS= read -r m; do umount -l "$m" || true; done \
    < <(awk '$2 ~ "^/var/lib/incus/" { print $2 }' /proc/self/mounts | sort -r)
  for m in $(ip -o link show type bridge | sed -n 's/^[0-9]*: \([^:@]*\).*/\1/p' | grep -xE 'boxnet|incusbr0|incusbr-[0-9]+|user-[0-9]+' || true); do
    ip link delete "$m"
  done
}

# An update of Incus that is at work, the nightly one or by hand. It has no lock, but
# after a TERM it ends as soon as an install that has begun is done (#323).
stop_updates() {
  local n who='(^| )[^ ]*/box-incus-update(\.sh)? '
  stop_units box-incus-update.timer box-incus-update.service || return 1
  pkill -TERM -f "$who" || return 0
  echo "waiting for an update of Incus to end"
  for n in $(seq 900); do pgrep -f "$who" >/dev/null || return 0; sleep 1; done
  return 1
}

purge_packages() {
  local disabled=""
  if [ -z "$stays" ]; then
    # Whatever ends this halfway, the next run needs an Incus that answers.
    trap 'systemctl start incus.socket incus-user.socket 2>/dev/null || true' EXIT
    stop_units incus-startup.service incus-user.service incus-user.socket incus.service incus.socket \
      || fail "Incus did not stop, so it stays installed. Run this again."
    # Its package leaves it running, and mounted.
    ! grep -qx lxcfs <<<"$(lines ${packages[@]+"${packages[@]}"})" || stop_units lxcfs.service
  fi
  [ ! -d "$box_etc/apparmor.d/disable" ] || disabled=1   # purges take this directory of apparmor's along when it is empty
  if [ "${#packages[@]}" -gt 0 ]; then
    # The option is for a package that a power cut left half unpacked.
    apt-get -o DPkg::Lock::Timeout=300 -o Dpkg::Options::=--force-remove-reinstreq purge -y "${packages[@]}" || fail "apt did not remove the packages, and says why above. Run this again."
  fi
  [ -z "$disabled" ] || mkdir -p "$box_etc/apparmor.d/disable"
  trap - EXIT
  [ -n "$stays" ] || rmdir "$var/lib/lxcfs" 2>/dev/null || true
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

everything() {
  local e kind name left=() f goes=""
  dpkg --configure -a   # after a run that was cut short
  systemctl start incus.socket incus-user.socket 2>/dev/null || true   # stopped by a run that was cut short
  read_incus
  if [ "${#others[@]}" -gt 0 ] && [ "$delete_others" -eq 0 ]; then refuse_others; fi

  stop_updates || fail "an update of Incus is still at work. Nothing was removed. Run this again when it is done."

  if [ -n "$broken" ]; then
    step "Incus does not answer: ending it"
    read_packages
    kill_incus
    purge_packages
  elif [ -n "$has_incus" ]; then
    step "granted users"; revoke_users
    if [ "${#others[@]}" -gt 0 ]; then step "what box did not make (--delete-others)"; drop_others || true; fi
  fi
  step "boxes, their network and firewall"
  [ -n "$stays" ] || goes=incus-goes
  [ "$keep_incus" -eq 0 ] || goes=incus-kept
  BOX_EVERYTHING="${goes:-incus-stays}" bash "$here/teardown-host.sh" --yes || fail "the host stack is not gone. Run this again."
  rm -f "$var/lib/systemd/timers/stamp-box-incus-update.timer"
  if [ -n "$has_incus" ] && [ -z "$broken" ]; then
    items=(); others=(); read_incus   # once more, as a box may have held one of these
    if [ "${#others[@]}" -gt 0 ]; then drop_others || fail "not everything that box did not make was deleted. Incus says why above. Run this again."; fi
    step "Incus: images, pool, bridge"; drop_init
  fi
  step "packages"; read_all
  # Once the packages are gone nobody can tell any more.
  grep -qx accounts-done "$box_record" || [ "${#packages[@]}" -eq 0 ] || apt-mark auto "${packages[@]}" >/dev/null || true
  grep -qx accounts-done "$box_record" || { cut_short_accounts | sed 's/^/made-/'; echo accounts-done; } | record
  purge_packages
  step "accounts and kernel settings"; take_back
  find "$etc_box" -mindepth 1 ! -path "$box_record" -delete

  # The host itself is asked, and not the steps.
  read_all
  for e in ${items[@]+"${items[@]}"}; do
    IFS="$S" read -r kind name _ <<<"$e"
    case "$kind $name" in "file $box_record"|box\ *) continue ;; esac
    if [ "$kind" = file ]; then
      for f in ${own[@]+"${own[@]}"}; do [ "$name" != "$f" ] || continue 2; done
    fi
    left+=("$kind $name")
  done
  if [ -z "$stays" ]; then
    ! type -P incus >/dev/null || left+=("incus")
    for f in "$var"/{lib,log,cache}/incus; do [ ! -e "$f" ] || left+=("$f"); done
  fi
  ! ip link show boxnet >/dev/null 2>&1 || left+=("the bridge boxnet")
  if [ "${#left[@]}" -gt 0 ]; then
    { echo; echo "box uninstall: still there:"; printf '  %s\n' "${left[@]}"
      echo "box itself and its record stay, so that this can be run again."; } >&2
    exit 1
  fi

  step "box itself"
  rm -rf -- "$etc_box" ${own[@]+"${own[@]}"}
  for f in "$etc_box" ${own[@]+"${own[@]}"}; do
    if [ -e "$f" ] || [ -L "$f" ]; then left+=("$f"); fi
  done
  [ "${#left[@]}" -eq 0 ] || fail "still there: ${left[*]}. Remove that by hand."
  echo
  if [ "${#keep[@]}" -gt 0 ]; then echo "Stays:"; as_text keep; fi
  echo "box uninstall: box is gone from this host, with everything it brought."
}

refuse_others() {
  {
    echo "box uninstall: box did not make these, and they would go too:"; as_text others
    echo "Nothing was removed. Move them away first, or agree to lose them: --delete-others"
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
if [ "$dry" -eq 1 ]; then echo "Nothing was changed (--dry-run)."; exit 0; fi
if [ "${#others[@]}" -gt 0 ] && [ "$delete_others" -eq 0 ]; then refuse_others; fi
if [ "$yes" -eq 0 ]; then
  [ -t 0 ] || fail "refusing to run without a terminal to confirm on. --yes (or BOX_YES=1) means yes." 2
  read -rp "Delete all that goes, for good? [y/N] " a || { echo "aborted"; exit 1; }
  case "$a" in y|Y|yes|YES|Yes) ;; *) echo "aborted"; exit 1 ;; esac
fi

# The copy: box's own tree is among what goes. The name of the unit is the lock.
if systemctl is-active --quiet "$unit" 2>/dev/null; then follow; fi   # started while this one asked
rm -rf "$run"; mkdir -m 0700 "$run"
cp "$here"/*.sh "$run/"
: > "$run/log"
args=(--work); [ "$delete_others" -eq 0 ] || args+=(--delete-others)
[ "$keep_incus" -eq 0 ] || args+=(--keep-incus)
systemctl reset-failed "$unit" 2>/dev/null || true
# shellcheck disable=SC2016  # expands in the unit
systemd-run --quiet --unit="$unit" --description="box uninstall --everything" --service-type=exec \
  --setenv=HOME=/root --setenv=BOX_YES=1 -p "StandardOutput=append:$run/log" -p "StandardError=append:$run/log" \
  bash -c 'rc=0; bash "$@" || rc=$?; echo "$rc" > "$0/exit"; exit "$rc"' \
  "$run" "$run/uninstall.sh" "${args[@]}" -- ${own[@]+"${own[@]}"} \
  || fail "systemd did not start the work. Nothing was removed."
echo "This goes on when the connection is lost. Log: $run/log"
follow
