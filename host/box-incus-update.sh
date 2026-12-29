#!/usr/bin/env bash
# box updates [show | on | off | now [--force]]: this host's updates of Incus (#323).
# The nightly service and 'now' run the same 'install', each in a unit of systemd: so no
# lost ssh session cuts apt off halfway, and a stop waits for a running install (#332).
#
# 'now' exits 0 when Incus is up to date, 3 when open sessions or running tasks made it
# wait (which is no failure for the service), and anything else when the update failed.
set -euo pipefail
export LC_ALL=C   # apt's and systemd's words are read below

timer=box-incus-update.timer; service=box-incus-update.service; by_hand=box-updates-now.service
state="${BOX_UPDATE_STATE:-/var/lib/box/incus-update}"   # "last <epoch> <how it ended>", "waiting <epoch> <version>"

usage() { echo "usage: box updates [show | on | off | now [--force]]" >&2; exit 2; }
die() { echo "box updates: $1" >&2; exit 1; }

force=""
case "$#:$*" in
  0:|1:show) verb=show ;;
  1:on|1:off|1:now) verb="$1" ;;
  "2:now --force"|"2:--force now") verb=now; force=1 ;;
  1:install) verb=install ;;   # internal: in the unit
  "2:install --force") verb=install; force=1 ;;
  *) usage ;;
esac

unit_is() { systemctl "is-$1" "$timer" 2>/dev/null || true; }
unit() { systemctl show -P "$1" "$2" 2>/dev/null || true; }
installed() { dpkg-query -W -f '${Version}' incus 2>/dev/null || true; }
day() { date -d "@$1" '+%F %H:%M'; }

# The build that waits, as "<epoch> <version>". What is installed decides, so one
# that came in another way (apt upgrade) does not wait any more.
waiting() {
  local since version
  read -r since version < <(sed -n 's/^waiting //p' "$state" 2>/dev/null) || return 0
  ! dpkg --compare-versions "$version" gt "$(installed)" || echo "$since $version"
}

# 'box doctor' prints these lines too: "problem:" is a fault there, "fix:" its remedy.
show() {
  local enabled active last when how since version days
  enabled="$(unit_is enabled)"; active="$(unit_is active)"
  last="$(sed -n 's/^last //p' "$state" 2>/dev/null)" || true
  case "$enabled" in
    disabled) echo "updates:  off, by choice: nothing updates Incus (turn them on: box updates on)" ;;
    enabled)  echo "updates:  on, every night; next: $(unit NextElapseUSecRealtime "$timer")" ;;
  esac
  if [ -n "$last" ]; then read -r when how <<<"$last"; echo "last run: $(day "$when"), $how"
  else echo "last run: none yet"; fi
  echo "Incus:    $(installed)"
  read -r since version <<<"$(waiting)"
  [ -z "$since" ] || echo "waiting:  $version, since $(day "$since")"

  [ "$enabled" != disabled ] || return 0
  if [ "$enabled" != enabled ]; then
    echo "problem: $timer is ${enabled:-not there}, so Incus gets no updates"
    echo "fix: box updates on"
  elif [ "$active" != active ]; then
    echo "problem: $timer is ${active:-not active}, so Incus gets no updates"
    echo "fix: box updates on"
  fi
  # Result, not is-failed: between two tries the unit is 'activating'.
  # And it is 'success' again during a retry and after a boot: the file knows better.
  if [[ "${how:-}" == "failed to read"* ]]; then
    echo "problem: the last Incus update could not read every package source: ${how##*(}" | tr -d ')'
    echo "fix: box updates now   (it shows which)"
  elif [ "$(unit Result "$service")" != success ] || [ "${how:-}" = failed ]; then
    echo "problem: the last Incus update failed"
    echo "fix: box updates now   (it shows why; the night's own words: journalctl -u box-incus-update)"
  fi
  [ -n "$since" ] || return 0
  days=$(( ($(date +%s) - since) / 86400 ))
  if [ "$days" -ge 7 ]; then
    echo "problem: Incus $version has waited $days days for a night in which nothing runs in Incus"
    echo "fix: box updates now   (it names what runs; let that end first, or add --force)"
  fi
}

# The copies of files into and out of boxes that a restart would cut off: 'box cp',
# 'incus file' and its mounts. Incus has no operation for these, but the host sees each at
# work, whoever began it (#355): for a container a child of the daemon, "forkfile", and for
# a VM a connection of the daemon to the agent in it. One a line, "<number> <box>: a file
# copy", with a number that the next one does not have. A client that only waits, a monitor
# say, has neither, and no box can make one: a child of the daemon it is not, and what a VM
# opens itself goes to the port that the daemon listens on. The first name in the cgroup's path
# is the host's, and what follows is of the box, whose root can write anything there.
copies() {
  local pid id cid at
  pid="$(unit MainPID incus.service)"
  { ps -o pid=,args= --ppid "${pid:-0}" 2>/dev/null | awk '$3 == "forkfile" { print $1, $NF }' | while read -r id at; do
      echo "$id $(sed -n 's/^0::\/lxc\.payload\.\([A-Za-z0-9_-]*\).*/\1/p' "${BOX_PROC:-/proc}/$at/cgroup" 2>/dev/null)"
    done || true
    ss --vsock -Hanp 2>/dev/null | awk -v me="pid=$pid," '{ n = split($5, a, ":"); port = a[n]; split($6, b, ":") }
      $2 == "LISTEN" { own[port] } $2 == "ESTAB" && index($0, me) { peer[port] = b[1] } END { for (p in peer) if (!(p in own)) print p, peer[p] }' | while read -r id cid; do
      at="$(grep -lsF "guest-cid = \"$cid\"" "${BOX_INCUS_RUN:-/run/incus}"/*/qemu.conf)" || true
      at="${at%/qemu.conf}"; echo "$id ${at##*/}"
    done || true
  } | sed -E 's/^([0-9]+) ([^_]+)_(.*)/\1 \3 (project \2)/; s/^([0-9]+) $/&a stopped box, or a volume/; s/$/: a file copy/' | sort
}

# What a restart of Incus would end, or wait for while no command works: the boxes with
# an open 'box shell', 'box exec' or console, and the tasks, an export say (#350). In
# every project, one a line. No answer is a failure and not "none". The upload before an
# import, of a box, a volume or an image, is no operation, nor is the download of an image
# or of an export that is done: the daemon holds the file open (#355).
running() {
  local ops pid
  ops="$(timeout -k 5 60 incus operation list local: --all-projects --format yaml </dev/null)" || return 1
  # By indentation: what stands under metadata, the session's own command, is deeper.
  awk '
    function done() { if (live && !token) print open ? (name == "" ? "a box that Incus does not name" : name) : (name == "" ? "" : name ": ") what; open = live = token = 0; name = "" }
    /^- /                { done() }
    /^(- |  )[a-z_]+:/   { part = substr($0, 3); sub(/:.*/, "", part) }
    /^(- |  )class: token$/ { token = 1 }   # one to join with can wait for days
    /^(- |  )description: /  { what = $0; sub(/^..description: /, "", what); open = what ~ /^(Executing command|Showing console)$/ }
    /^(- |  )status: (Running|Pending)$/ { live = 1 }
    part == "resources" && /- \/1.0\/instances\// {
      name = $0; sub(/.*\/instances\//, "", name)
      if (sub(/\?project=/, " (project ", name)) name = name ")" }
    END { done() }' <<<"$ops" | sort -u
  pid="$(unit MainPID incus.service)"
  find "${BOX_PROC:-/proc}/${pid:-0}/fd" -regextype posix-extended -lname '/var/lib/incus/*' -printf '%l\n' 2>/dev/null |
    awk '/^\/var\/lib\/incus\/(backups|images|isos)\// { print "the file of an import or export"; exit }' || true
}

apt=(env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600)
# Only incus, and through it the Incus packages of the same build. A changed file
# under /etc keeps the operator's version, and nothing is ever removed.
apt_incus=("${apt[@]}" -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
upgrade=(install -y --no-remove --only-upgrade incus)

how=failed; new=""; installing=""; stopping=""   # what 'install' has found out so far
record() {
  local since version
  read -r since version <<<"$(waiting)"
  [ -z "$new" ] || version="$new"   # a newer build does not start the wait anew
  mkdir -p "$(dirname "$state")"
  { echo "last $(date +%s) $how"
    ! dpkg --compare-versions "${version:-0}" gt "$(installed)" || echo "waiting ${since:-$(date +%s)} $version"
  } > "$state.new"
  mv "$state.new" "$state"
}

# A stop, as at a shutdown. Bash runs this when the command it waits for has ended, so
# a running install is finished first; the service lets it. What runs through 'soon' ends
# at once: bash leaves a 'wait' for a signal (#355).
child=""
stop() { stopping=1; [ -n "$installing" ] || { how="stopped before an install"; [ -z "$child" ] || kill "$child" 2>/dev/null || true; exit 143; }; }
soon() {
  local rc=0
  "$@" & child=$!
  wait "$child" || rc=$?
  child=""; return "$rc"
}

# Not of Incus, but root's nightly work too: a pool where btrfs has lost count of who
# uses what holds no container to its size until it is counted anew (#340). First what
# is deleted has to be gone, or it loses count again. The time limit ends the wait, and
# the kernel counts on.
recount() {
  local d l p
  for d in "${BOX_BTRFS_SYS:-/sys/fs/btrfs}"/*/qgroups/inconsistent; do
    l="$(cat "${d%/qgroups/inconsistent}/label" 2>/dev/null)" || continue
    p="${BOX_POOLS:-/var/lib/incus/storage-pools}/$l"
    if [ -z "$l" ] || [ ! -d "$p" ] || [ "$(cat "$d")" = 0 ]; then continue; fi
    echo "counting anew who uses what on $p"
    { soon timeout 600 btrfs subvolume sync "$p" && soon timeout 1800 btrfs quota rescan -w "$p"; } ||
      echo "box updates: that failed, or is not done yet. 'box disk' says whether the count is right" >&2
  done
}

# Into a file and not to the caller: when the caller is gone, writing to it fails, and dpkg
# stops at that. The name of the unit lets one run at a time.
now() {
  local log rc=0
  case "$(unit ActiveState "$by_hand")" in active|activating) die "'box updates now' is running already. How it ended: box updates" ;; esac
  log="$(mktemp "${BOX_RUN:-/run}/box-updates.XXXXXX")"
  # shellcheck disable=SC2064
  trap "rm -f '$log'" EXIT
  trap 'echo; echo "box updates: it goes on without you. How it ended: box updates" >&2; exit 130' INT
  systemd-run --quiet --wait --collect --unit="$by_hand" --description="box updates now" \
    -p KillMode=process -p TimeoutStopSec=900 -p "StandardOutput=append:$log" -p "StandardError=append:$log" \
    bash "$0" install ${force:+--force} &
  tail -n +1 -f --pid="$!" "$log"
  wait "$!" || rc=$?
  exit "$rc"
}

install() {
  local plan open copy="" earlier="" try source=0
  trap record EXIT; trap stop TERM
  recount
  # A source that cannot be read is a failure, but the install goes on: it may be
  # somebody else's (#317).
  soon "${apt[@]}" -o APT::Update::Error-Mode=any update || source=$?
  plan="$("${apt_incus[@]}" -s "${upgrade[@]}")"
  if ! grep -qE '^(Inst|Conf|Remv) ' <<<"$plan"; then
    new="$(installed)"; how="nothing new"
    echo "Incus $new is the newest build."
  else
    new="$(sed -nE 's/^(Inst|Conf) incus (\[[^]]*\] )?\(([^ )]+).*/\3/p' <<<"$plan" | head -n 1)"
    # Before the look at what runs, so that little time is between that and the install.
    soon "${apt_incus[@]}" --download-only "${upgrade[@]}"
    if [ -z "$force" ]; then
      # Up to 25 seconds, for box's own short calls look the same as a session.
      for try in 1 2 3 4 5 6; do
        [ "$try" = 1 ] || sleep 5
        open="$(running)" || die "Incus does not say what runs, so $new was not installed. --force installs without asking"
        copy="$(copies)"
        [ -n "$open$copy" ] || break
        [ "$try" != 2 ] || earlier="$copy"
      done
      # A copy or session that has ended leaves its trace for some 10 seconds: only what was
      # there 20 seconds ago counts. And a session in a VM has such a connection too.
      copy="$(grep -xF -f <(echo "$earlier") <<<"$copy" | cut -d' ' -f2- | grep -vxF -f <(echo "${open//$'\n'/: a file copy$'\n'}: a file copy") | sort -u)" || true
      open+="${open:+${copy:+$'\n'}}$copy"
      if [ -n "$open" ]; then
        how="waited, something ran in Incus"
        [ "$source" -eq 0 ] || how="failed to read a package source (Incus $new waits, something ran in it)"
        { echo "box updates: Incus $new waits. Its install would end these sessions, tasks and copies:"
          echo "  ${open//$'\n'/$'\n'  }"
          echo "The first night without any installs it. At once, whatever runs: box updates now --force"; } >&2
        exit 3
      fi
    fi
    installing=1; "${apt_incus[@]}" "${upgrade[@]}"
    # The package's scripts do not say when the daemon stayed down.
    [ -n "$stopping" ] || running >/dev/null || die "Incus $new is installed, but does not answer. See: journalctl -u incus"
    how="installed $new"; echo "Incus $new is installed."
  fi
  if [ "$source" -ne 0 ]; then
    how="failed to read a package source ($how)"
    echo "box updates: apt could not read every package source, see above" >&2
    exit "$source"
  fi
  # The failure of an earlier night is over, too.
  systemctl reset-failed "$service" 2>/dev/null || true
}

[ "$verb" != show ] || { show; exit 0; }
[ "$(id -u)" -eq 0 ] || exec sudo -- bash "$0" "$verb" ${force:+--force}
[ "$(unit_is enabled)" != not-found ] || die "$timer is not there. Install box again ('box help updates' has the command)"
case "$verb" in
  on) systemctl enable --now "$timer"; echo "Incus updates are on." ;;
  off)
    systemctl disable --now "$timer"
    # A try that failed would come back in ten minutes. A running one ends by itself.
    [ "$(unit SubState "$service")" != auto-restart ] || systemctl stop "$service"
    echo "Incus updates are off, also after the next 'box setup-host'. By hand: box updates now" ;;
  now) now ;;
  install) install ;;
esac
