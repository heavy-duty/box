#!/usr/bin/env bash
# box grant <user> — give a host user the restricted tier (#74).
#
# The tier rides incus-user: the user lands in an auto-created project
# user-<uid> and can only ever see their own instances. What incus-user does
# NOT do is put them on box's hardened network — it auto-creates a private
# bridge incusbr-<uid> (a plain NAT bridge: no firewall, no DNS isolation, IPv6 on,
# none of box's contract) and pins the project to it. The full write-up is in
# docs/plans/2026-07-18-restricted-tier.md.
#
# So granting is a per-user CONVERGENCE, and it must be run by an admin:
#   1. touch incus-user AS the user, so the lazy project exists to converge. That
#      process alone may open incus-user's socket
#   2. unpin the private bridge (drop eth0 from the project's default profile)
#   3. restrict the project's network access to boxnet and ONLY boxnet —
#      "boxnet,incusbr-<uid>" would leave an unhardened NAT bridge one
#      '--network' flag away from any box they mint
#   4. allow snapshots (incus-user blocks them; box's clone workflow is built
#      on them)
#   5. allow backups (blocked too; 'box export' rides the backup API — #70)
#   6. block graphics cards (incus-user allows them all), but for a project that
#      has one of 'box gpu' (#346)
#   7. limit the disk and the pool, and install the shipped box-profile profile
#   8. let the user open incus-user's socket (#354), LAST: a run that ends anywhere
#      before leaves them with no access at all (#350)
#
# Idempotent: every step converges, so re-running (including after a box
# upgrade, to refresh the profile) is safe. incus-user never rewrites a
# project it already created (verified against its source: setup is skipped
# once the project exists and the user's certificate is trusted), so nothing
# here is fighting a re-sync.
set -euo pipefail

self="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
here="$(dirname "$(dirname "$self")")"
# shellcheck source=SCRIPTDIR/profile-update.sh
. "$here/host/profile-update.sh"
# shellcheck source=SCRIPTDIR/disk.sh
. "$here/host/disk.sh"
# shellcheck source=SCRIPTDIR/user-socket.sh
. "$here/host/user-socket.sh"

usage() {
  echo "usage: box grant [--service [--share GROUP | --unshare]] [--disk SIZE | --pool NAME --pool-size SIZE] [--memory SIZE|none] [--cpu N|none] [--instances N|none] <user>" >&2
  exit 2
}

# --service (#281): the user is a SERVICE, not a person — a no-login system
# account a daemon runs as (gig or crew, heavy-duty/handbook proposal 0011).
# No host paths: incus-user's default lets a user attach disks under its home, which
# for a service means its own secrets mounted into an untrusted instance — the project
# is pinned to restricted.devices.disk=managed.
service=0
user=""
# --pool/--pool-size (#282) and the caps (#283) converge only when given: a
# re-run without them leaves what an earlier grant set (the pool is read back
# from the project's user.box.pool marker for the profile's root, below).
pool=""; pool_size=""; disk=""; cap_memory=""; cap_cpu=""; cap_instances=""
# --share GROUP / --unshare (#287): a shared tenant is a service grant a group
# operates through 'box --as'. Converged only when given, like the pool.
share_group=""; unshare=0
need_val() {
  if [ "$#" -lt 2 ] || [ -z "$2" ] || [ "${2#-}" != "$2" ]; then echo "box grant: $1 needs a value" >&2; usage; fi
}
args=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --service) service=1 ;;
    --pool)        need_val "$@"; pool="$2"; shift ;;
    --pool-size)   need_val "$@"; pool_size="$2"; shift ;;
    --disk)        need_val "$@"; disk="$2"; shift ;;
    --memory)      need_val "$@"; cap_memory="$2"; shift ;;
    --cpu)         need_val "$@"; cap_cpu="$2"; shift ;;
    --instances)   need_val "$@"; cap_instances="$2"; shift ;;
    --share)       need_val "$@"; share_group="$2"; shift ;;
    --unshare)     unshare=1 ;;
    -*) usage ;;
    *) [ -z "$user" ] || usage; user="$1" ;;
  esac
  shift
done
[ -n "$user" ] || usage

if [ -n "$share_group" ] || [ "$unshare" -eq 1 ]; then
  [ "$service" -eq 1 ] || { echo "box grant: --share and --unshare are for service grants (--service): a person's project is theirs alone" >&2; exit 2; }
  if [ -n "$share_group" ] && [ "$unshare" -eq 1 ]; then echo "box grant: --share and --unshare together make no sense" >&2; exit 2; fi
fi
if [ -n "$share_group" ]; then
  [[ "$share_group" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || { echo "box grant: --share needs a group name, got '$share_group'" >&2; exit 2; }
  # The tenant's name lands in a sudoers.d file name and in 'box --as', both of
  # which take this charset only (sudo's includedir skips a name with a dot).
  [[ "$user" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || { echo "box grant --share: '$user' is not a name sudoers.d and 'box --as' can carry (lowercase letters, digits, _ and -)" >&2; exit 2; }
fi
share_bin="${BOX_SHARE_BIN:-/usr/bin/box}"
share_dir="${BOX_SHARE_DIR:-/etc/box/shares}"
sudoers_d="${BOX_SUDOERS_D:-/etc/sudoers.d}"

size_re='^[0-9]+(B|kB|KB|MB|GB|TB|KiB|MiB|GiB|TiB)?$'
if [ -n "$pool" ] || [ -n "$pool_size" ]; then
  if [ -z "$pool" ] || [ -z "$pool_size" ]; then echo "box grant: --pool and --pool-size go together" >&2; exit 2; fi
  [[ "$pool" =~ ^[a-z][a-z0-9-]{0,62}$ ]] || { echo "box grant: --pool must be a lower-case name (letters, digits, '-'), got '$pool'" >&2; exit 2; }
  [ "$pool" != default ] || { echo "box grant: --pool default is the host's shared pool — a grant pool is its own" >&2; exit 2; }
  if ! [[ "$pool_size" =~ $size_re ]] || [ "${#pool_size}" -gt 12 ]; then
    echo "box grant: --pool-size must be a size like 200GiB, got '$pool_size'" >&2; exit 2
  fi
fi
if [ -n "$pool" ] && [ "$(size_bytes "$pool_size")" -lt $((2 * GiB)) ]; then
  echo "box grant: --pool-size must be 2GiB or more, as 1 GiB of a pool is kept for images and metadata" >&2; exit 2
fi
if [ -n "$disk" ]; then
  [ -z "$pool" ] || { echo "box grant: --disk is a share of the pool 'default', and --pool gives a pool of its own. Take one" >&2; exit 2; }
  if ! [[ "$disk" =~ $size_re ]] || [ "${#disk}" -gt 12 ]; then echo "box grant: --disk must be a size like 200GiB, got '$disk'" >&2; exit 2; fi
fi
[ -z "$cap_memory" ] || [ "$cap_memory" = none ] || { [[ "$cap_memory" =~ $size_re ]] && [ "${#cap_memory}" -le 12 ]; } \
  || { echo "box grant: --memory must be a size like 16GiB, or none — got '$cap_memory'" >&2; exit 2; }
for c in "cpu:$cap_cpu" "instances:$cap_instances"; do
  v="${c#*:}"; [ -z "$v" ] || [ "$v" = none ] || [[ "$v" =~ ^[1-9][0-9]{0,4}$ ]] \
    || { echo "box grant: --${c%%:*} must be a whole number, or none — got '$v'" >&2; exit 2; }
done

# shellcheck source=SCRIPTDIR/as-root.sh
. "$(dirname "$0")/as-root.sh"
# shellcheck source=SCRIPTDIR/record.sh
. "$(dirname "$0")/record.sh"
as_root "$self" "${args[@]}"
no_uninstall
# This host's Incus, in its default project, whatever the client has saved (#312).
export INCUS_PROJECT=default INCUS_REMOTE=local

# The incus CLI as the granted user, whom incus-user knows by uid alone. The socket is
# open to root only, so this process gets root's way past file modes, which the user
# cannot take from it (#350, #354). With that it must not write where the user can put a
# link: its home is a throwaway one of root's. A --system account has none anyway (#281).
# The socket is named because the CLI takes the admin's where it may, and incus-user would
# never hear of it (#99). stdin pinned: with a terminal the CLI can ask, and wait for ever.
tmp_home=""
run_as_incus() {   # run_as_incus <seconds> <arguments of incus...>
  local t="$1"; shift
  # Their own project is Incus's choice, and 'default' is closed to them.
  setpriv --reuid="$uid" --regid="$(id -g "$user")" --clear-groups --inh-caps=+dac_override --ambient-caps=+dac_override -- \
    env -u INCUS_PROJECT INCUS_REMOTE=local INCUS_SOCKET="$user_socket" HOME="$tmp_home" INCUS_CONF="$tmp_home/incus" \
    timeout --foreground "$t" incus "$@" </dev/null
}

getent passwd "$user" >/dev/null || { echo "box grant: no such user: $user" >&2; exit 1; }
if [ -n "$share_group" ]; then
  getent group "$share_group" >/dev/null || { echo "box grant --share: no such group: $share_group (box never creates host groups; groupadd it first)" >&2; exit 1; }
  [ -x "$share_bin" ] || { echo "box grant --share: $share_bin is not there. Every member runs that one, so install box again ('box help updates' has the command)" >&2; exit 1; }
fi
uid="$(id -u "$user")"
[ "$uid" -eq 0 ] && { echo "box grant: root does not need a tier — UID 0 owns the daemon socket outright." >&2; exit 1; }

# Every grant has a limit for disk, which counts as promised in full (#340). Looked at
# before anything is changed, and again where it is set.
grant_disk() {   # grant_disk <pool> <bytes>: false, with the reason, when the pool has less
  local used free
  disk_project="user-$uid"
  { disk_load "" && disk_facts="$(disk_sums "")"; } || { echo "box grant: Incus does not say how much disk there is" >&2; return 1; }
  if used="$(disk_away "$1")"; then echo "box grant: $used" >&2; return 1; fi
  used="$(awk -F'\t' -v p="$1" -v g="$disk_project" '$1 == "disk" && $2 == p && $3 == g { n += $11 == "-" || ($10 != "?" && $10 + 0 > $11 + 0) ? $10 : $11 } END { printf "%.0f", n }' <<<"$disk_facts")"
  # What is left for others, and what this grant holds already.
  free="$(awk -F'\t' -v p="$1" -v g="$disk_project" -v u="$used" '$1 == "grant" && $2 == p && $3 == g { n += $5 } $1 == "pool" && $2 == p { n += $9 } END { printf "%.0f", n + u }' <<<"$disk_facts")"
  if [ "$2" -gt "$free" ]; then
    echo "box grant: pool '$1' cannot promise $(disk_human "$2") to $user: $(disk_human "$free") are left for this grant (see: box disk)" >&2; return 1
  elif [ "$2" -lt "$used" ]; then
    echo "box grant: $user's boxes and disks may take $(disk_human "$used") already, more than $(disk_human "$2") (see: box disk)" >&2; return 1
  fi
}
# The stack the tier converges ONTO must exist first. Checked via the daemon,
# not config files: setup-host is the only thing that builds boxnet. Before the disk, of
# which there is none either on a host that is not set up (#362).
need_stack() {
  local err
  err="$(incus network show boxnet 2>&1 >/dev/null </dev/null)" && return 0
  echo "box grant: Incus does not show boxnet: ${err:-no reason given}" >&2
  echo "           If this host has no box stack yet, build it first: box setup-host" >&2; exit 1
}
had_pool=""; had_limit=""
if shown="$(incus project show "user-$uid" 2>/dev/null </dev/null)"; then
  owner="$(made_for <<<"$shown")"
  if [ -n "$owner" ] && [ "$owner" != "$user" ]; then
    echo "box grant: project user-$uid was made for '$owner', who had this uid before, and $user would get all that is in it. Nothing was changed." >&2
    echo "  To delete it, with its boxes:  box revoke $user --purge" >&2
    echo "  If $user is the same person with a new name:  incus project set user-$uid --property description='User restricted project for \"$user\" ($uid)'" >&2
    exit 1
  fi
  { had_pool="$(incus project get "user-$uid" user.box.pool </dev/null)" && had_limit="$(incus project get "user-$uid" limits.disk </dev/null)"; } ||
    { echo "box grant: Incus does not say what $user has already. Nothing was changed." >&2; exit 1; }
else need_stack
fi
if [ -n "$disk" ]; then
  [ -z "$had_pool" ] || { echo "box grant: $user has a pool of its own, '$had_pool', so --disk does not go with it" >&2; exit 1; }
  grant_disk default "$(size_bytes "$disk")" || { echo "  Nothing was changed." >&2; exit 1; }
elif [ -z "$pool$had_pool$had_limit" ]; then
  echo "box grant: say how much disk $user's boxes may take together: --disk 200GiB, of the pool 'default'," >&2
  echo "  or a pool of its own: --pool NAME --pool-size SIZE. What is left: box disk. Nothing was changed." >&2
  exit 2
elif [ -n "$pool" ] && { ! incus storage show "$pool" >/dev/null 2>&1 </dev/null || pool_unmade "$pool"; }; then
  room="$(host_room)" || { echo "box grant: could not read the free space of this host. Nothing was changed." >&2; exit 1; }
  # What an unfinished one would still have taken: its file goes first (#365).
  if read -r size blocks < <(stat -c '%s %b' "$INCUS_DISKS/$pool.img" 2>/dev/null); then room=$((room + size - blocks * 512)); fi
  if [ "$(size_bytes "$pool_size")" -gt "$room" ]; then
    echo "box grant --pool: $pool_size does not fit on this host: it can give $(disk_human $((room > 0 ? room : 0))) and keep its reserve. Nothing was changed." >&2
    echo "  A share of the pool 'default' needs none of that: --disk SIZE" >&2
    exit 1
  fi
fi

# --unshare first of all: whatever fails below, the group's way in is gone
# (#318). The rule before its record, so a rule is never live without one.
if [ "$unshare" -eq 1 ]; then
  rm -f -- "$sudoers_d/box-share-$user"
  rm -f -- "$share_dir/$user"
  echo "share: $user is no longer shared ('box --as $user' now refuses everyone)"
fi
dead_shares

# An incus-admin member gets the full convergence anyway (#99): a project of their own,
# which nothing else provisions. That is no confinement: the end says so.
admin_member=0
groups="$(id -nG "$user")"
if [[ " $groups " == *" incus-admin "* ]]; then
  admin_member=1
fi
# A service in incus-admin is not fenced by anything this grant converges: the
# admin socket wins (see the caveat at the end). The whole point of a service
# grant is the fence, so refuse rather than hand out a project that binds
# nothing (#281).
if [ "$service" -eq 1 ] && [ "$admin_member" -eq 1 ]; then
  echo "box grant --service: $user is in 'incus-admin', which no grant can fence; remove it first:  gpasswd -d $user incus-admin" >&2
  exit 1
fi

need_stack

# incus-user is the mechanism under the whole tier. Debian's
# incus package ships it; a host without it cannot hold this tier at all.
if ! systemctl is-active --quiet incus-user.socket; then
  : >> "$user_list"   # without it the unit fails
  systemctl enable --now incus-user.socket 2>/dev/null \
    || { echo "box grant: incus-user.socket does not start, and nobody has the restricted tier without it (see: box doctor)." >&2; exit 1; }
fi

# Nothing to take back when a step fails: the access comes last. A user who has it
# from an earlier grant keeps it, and is told.
had_access=0
! may_connect "$uid" || had_access=1
failed() {
  if [ "$had_access" -eq 1 ]; then
    echo "box grant: FAILED with $user still holding the access of an earlier grant." >&2
    echo "           their project may be part-converged; a re-run converges the rest." >&2
    echo "           if their access is not acceptable while you fix the cause:  box revoke $user" >&2
  else
    echo "box grant: FAILED — this gave $user no access; fix the cause and re-run" >&2
  fi
  [ "$admin_member" -eq 0 ] || echo "box grant: NOTE — $user is in 'incus-admin', and keeps full access through that:  gpasswd -d $user incus-admin" >&2
}
cleanup_home() { [ -z "$tmp_home" ] || rm -rf -- "$tmp_home" || true; }
# The share's two files are written under these names, and moved into place last
# (step 7c). sudo skips a name with a dot, so the rule is not live before that.
tmp_record="$share_dir/.$user.tmp"; tmp_rule="$sudoers_d/.box-share-$user.tmp"
cleanup_share_tmp() { [ -z "$share_group" ] || rm -f -- "$tmp_record" "$tmp_rule" || true; }
trap 'trap "" INT; cleanup_home; cleanup_share_tmp; failed' EXIT
tmp_home="$(mktemp -d)"

project="user-$uid"

[ -e "$user_socket" ] \
  || { echo "box grant: incus-user is active but $user_socket is not there — nothing can provision $project (journalctl -u incus-user)" >&2; exit 1; }

# 1. The project is created LAZILY, on the user's first contact with
# incus-user — an admin cannot pre-create it (incus-user would fight over
# it), so make that first contact happen now, as the user.
#
# A power cut soon after that contact can leave their certificate or key empty, and
# incus-user never makes them anew while the folder is there (#360). It keeps what it
# knows of them in memory, so it is stopped first; the next connection starts it.
state="${INCUS_DISKS%/disks}/users/$uid"
healed=0
if [ -d "$state" ] && { [ ! -s "$state/client.crt" ] || [ ! -s "$state/client.key" ]; }; then
  echo "certificate: that of $user is empty, so it is made anew. incus-user restarts for it: open 'box shell' and 'box exec' of other restricted users end"
  systemctl stop incus-user.service || { echo "box grant: incus-user did not stop, so $user's certificate was not made anew" >&2; exit 1; }
  rm -rf -- "$state"
  healed=1
fi
preexisting=0
if ! incus project show "$project" >/dev/null 2>&1 </dev/null; then
  echo "project: touching incus-user as $user to create $project..."
  # The touch's own stderr is kept (#281): swallowed, a client that failed
  # before it ever connected (no home for its config) read as incus-user's fault.
  # Up to three attempts, 2s apart: right after a purge removed this uid's
  # incus-user state, the first contact can meet a reset socket (measured in
  # the rehearsal: "read: connection reset by peer") and succeed a moment
  # later. A timeout (124) is not retried — that is a wedge, not a blip.
  touch_rc=0
  for attempt in 1 2 3; do
    touch_rc=0
    touch_err="$(run_as_incus 60 project list 2>&1 >/dev/null)" || touch_rc=$?
    if [ "$touch_rc" -eq 0 ] || [ "$touch_rc" -eq 124 ]; then break; fi
    if incus project show "$project" >/dev/null 2>&1 </dev/null; then break; fi
    [ "$attempt" -eq 3 ] || sleep 2
  done
  if ! incus project show "$project" >/dev/null 2>&1 </dev/null; then
    echo "box grant: incus-user did not create $project — is incus-user.socket healthy? (journalctl -u incus-user)" >&2
    if [ "$touch_rc" -eq 124 ]; then
      echo "  the touch as $user timed out after 60s" >&2
    elif [ -n "$touch_err" ]; then
      echo "  the touch as $user said: $touch_err" >&2
      case "$touch_err" in *"connection reset by peer"*)
        echo "  incus-user may still cache this uid's purged state — restart it, then re-run:  systemctl stop incus-user.service" >&2 ;;
      esac
    fi
    exit 1
  fi
  echo "project: $project created"
else
  preexisting=1
  echo "project: $project already exists"
  [ "$healed" -eq 0 ] || run_as_incus 60 project list >/dev/null \
    || { echo "box grant: incus-user made no new certificate for $user (journalctl -u incus-user)" >&2; exit 1; }
fi
# Theirs is on the disk before anything builds on it.
[ ! -d "$state" ] || sync -f -- "$state"

# 2. Unpin the private bridge. incus-user's default profile carries an eth0
# on incusbr-<uid>; while ANY profile references that bridge, the narrowing
# below is rejected by incus's own validation. Removing the device is also
# what it looks like: the default profile in this project places no network —
# box-profile is the only door, which is the placement contract working.
if incus --project "$project" profile device get default eth0 type >/dev/null 2>&1 </dev/null; then
  incus --project "$project" profile device remove default eth0 >/dev/null </dev/null
  echo "profile: removed the private-bridge eth0 from $project's default profile"
fi

# box sets no limit per pool here (7b), but an admin can. One on a pool that was
# deleted since stays, and Incus then refuses every change of the project, 'unset'
# too (#335).
all_pools="$(ask "storage-pools?recursion=1" name)"
config="$(incus project show "$project" </dev/null)"
gone="$(sed -n 's/^  limits\.disk\.pool\.\([^:]*\): .*/\1/p' <<<"$config" | grep -vxF -e "$all_pools" || true)"
if [ -n "$gone" ]; then
  while read -r g; do config="$(grep -vF "  limits.disk.pool.$g: " <<<"$config")"; done <<<"$gone"
  incus project edit "$project" <<<"$config"
  echo "pool: the limits of ${gone//$'\n'/, } went, there is no such pool any more"
fi

# 3. boxnet, and ONLY boxnet. The auto-created incusbr-<uid> is a stock NAT
# bridge with none of box's hardening — listing it here would keep a
# one-flag escape from the isolation contract open forever. Narrowed, the
# hardened network is not the default placement but the only one possible.
# This can fail honestly: an instance the user already parked on the private
# bridge blocks the narrowing, and incus's error names it.
if ! err="$(incus project set "$project" restricted.networks.access=boxnet 2>&1 </dev/null)"; then
  echo "box grant: could not restrict $project to boxnet:" >&2
  echo "  $err" >&2
  echo "  (an instance still on the private bridge blocks this — move or delete it, then re-run)" >&2
  exit 1
fi
# The private bridge's name follows incus-user's own rule (revoke-user.sh
# mirrors it too): incusbr-<uid>, or user-<uid> when that would not fit an
# interface name — naming the wrong one here would be a true claim with the
# wrong noun on big-uid (SSSD/AD) hosts.
bridge="incusbr-$uid"; [ "${#bridge}" -gt 15 ] && bridge="user-$uid"
echo "network: $project restricted to boxnet (the private $bridge is unreferenced and unreachable)"

# 4. Snapshots. incus-user projects block them by default, and box's whole
# reuse story — log in once, snapshot, clone forever — is snapshots.
incus project set "$project" restricted.snapshots=allow </dev/null
echo "snapshots: allowed"

# 5. Backups. 'box export' rides incus's backup API — an export IS "create a
# backup, download it, delete it" — and a restricted project blocks that by
# default: restricted.backups=block the moment restricted=true (Incus,
# internal/server/project/permissions.go, enforced by AllowBackupCreation).
# 'box import' needs no key of its own — restoring a backup file is plain
# instance creation. Same convergence as snapshots, for the same reason: the
# tier is the same workflows on your own boxes, and export/import are
# workflows (#70).
incus project set "$project" restricted.backups=allow </dev/null
echo "backups: allowed ('box export' rides them, #70)"

# 6. Graphics cards (#346). incus-user lets its projects attach any card of the host,
# to a container beside the host's own driver, or to a VM, which takes the card from
# whoever has it. It opens no other way to one: pci, usb and unix-* devices and raw.*
# keys are blocked in a restricted project that does not name them (allRestrictions in
# Incus 7.0.2). 'box gpu give' opens this for the project that gets a card, and closes
# it when the card leaves. Incus refuses to close it under a device.
if err="$(incus project set "$project" restricted.devices.gpu=block 2>&1 </dev/null)"; then
  echo "graphics cards: none may be attached, but for one of 'box gpu give'"
elif [[ "$err" == *"GPU devices are forbidden"* ]] && held="$(bash "$here/host/gpu.sh" holders)" && grep -qE "^$project\|([^|]*\|){6}1\|" <<<"$held"; then
  echo "NOTE: $user can attach any graphics card of this host, as a box of theirs has one of 'box gpu':"
  echo "        $err"
  echo "      'box gpu take' closes that again."
else
  echo "box grant: could not close the graphics cards for $project:" >&2
  echo "  $err" >&2
  echo "  (an instance or profile with a card blocks this — take that device off, then re-run)" >&2
  exit 1
fi

# Nothing of the project may live on another pool: Incus closes the pool under a
# volume, and then refuses every later change in the project (#317). Before 6b, so
# that a refusal leaves the grant as it was.
target="${pool:-$(incus project get "$project" user.box.pool </dev/null)}"; target="${target:-default}"
if [ -n "$target" ]; then
  others="$(ask "storage-pools?recursion=1" name)"
  while read -r other; do
    if [ -z "$other" ] || [ "$other" = "$target" ]; then continue; fi
    refs="$(incus storage show "$other" </dev/null)"
    # The two profiles that this grant moves itself, and image caches, may be there.
    refs="$(awk -v p="?project=$project" '
      /^used_by:/ { on = 1; next } on && !/^ *- / { on = 0 }
      on { r = $2; n = length(r) - length(p)
           if (n < 1 || substr(r, n + 1) != p) next
           r = substr(r, 6, n - 5)
           if (r !~ /^images\// && r != "profiles/default" && r != "profiles/box-profile") print "    " r }' <<<"$refs")"
    if [ -n "$refs" ]; then
      echo "box grant: $project cannot be confined to pool '$target': on pool '$other' it still has" >&2
      echo "$refs" >&2
      echo "  Move or delete that, then re-run." >&2
      exit 1
    fi
  done <<<"$others"
fi

# 6b. A pool of the grant's own (#282). A full tenant pool then fails that
# tenant and never 'default', which carries every other guest. Created as a
# btrfs loop file of the given size, or adopted when an earlier grant of THIS
# user made it (the marker user.box.grant=user-<uid>, as a name can change); anything else is refused and never
# resized or deleted here. 7b confines the project to it.
# Incus sets no limit while an instance has no size, and incus-user's profile has none.
[ -n "$(incus --project "$project" profile device get default root size 2>/dev/null </dev/null)" ] \
  || incus --project "$project" profile device set default root size=10GiB >/dev/null 2>&1 </dev/null || true
if [ -n "$pool" ]; then
  # A power cut while an earlier grant of theirs made it.
  if pool_unmade "$pool" && [ "$(incus storage get "$pool" user.box.grant </dev/null 2>/dev/null)" = "$project" ]; then
    err="$(incus storage delete "$pool" </dev/null 2>&1)" || { echo "box grant --pool: pool '$pool' was never finished, and could not be deleted to make it anew: $err" >&2; exit 1; }
    echo "pool: $pool was never finished, and nothing was on it. It is made anew"
  fi
  if incus storage show "$pool" >/dev/null 2>&1 </dev/null; then
    driver="$(incus storage show "$pool" </dev/null | awk '/^driver:/{print $2}')"
    owner="$(incus storage get "$pool" user.box.grant </dev/null 2>/dev/null || true)"
    have="$(incus storage get "$pool" size </dev/null 2>/dev/null || true)"
    [ "$owner" = "$project" ] || { echo "box grant --pool: pool '$pool' exists and is not $user's grant pool (user.box.grant=${owner:-unset}) — choose another name" >&2; exit 1; }
    [ "$driver" = btrfs ] || { echo "box grant --pool: pool '$pool' is $driver, not btrfs" >&2; exit 1; }
    if [ -z "$have" ] || [ "$(size_bytes "$have" 2>/dev/null || echo 0)" -lt "$(size_bytes "$pool_size")" ]; then
      echo "box grant --pool: pool '$pool' is ${have:-of unknown size}, smaller than $pool_size — box never resizes a pool; grow it by hand or pick a smaller --pool-size" >&2; exit 1
    fi
    echo "pool: $pool already exists ($have, btrfs, $user's)"
  else
    if ! err="$(incus storage create "$pool" btrfs size="$pool_size" btrfs.mount_options="$POOL_MOUNT" user.box.grant="$project" </dev/null 2>&1)"; then
      echo "box grant --pool: could not create pool '$pool': $err" >&2; exit 1
    fi
    echo "pool: created $pool ($pool_size btrfs loop file) for $user"
  fi
  pool_reserve "$pool" || { echo "box grant --pool: the pool is not reserved in full, so $user does not get it" >&2; exit 1; }
  # The pool's size is the project's disk budget too, but for the reserve (#340).
  { disk_load "" && disk_facts="$(disk_sums "")"; } || { echo "box grant --pool: Incus does not say how large '$pool' is" >&2; exit 1; }
  if err="$(disk_away "$pool")"; then echo "box grant --pool: $err" >&2; exit 1; fi
  budget=$(($(disk_of pool "$pool" 4) - $(disk_of pool "$pool" 8)))
  if ! err="$(incus project set "$project" limits.disk="$budget" </dev/null 2>&1)"; then
    echo "box grant --pool: could not set limits.disk=$(disk_human "$budget") on $project: $err" >&2; exit 1
  fi
  incus project set "$project" user.box.pool="$pool" </dev/null
  echo "disk: $user's boxes and disks may take $(disk_human "$budget") on $pool. The rest is for images and metadata"
elif [ -n "$disk" ]; then
  # The admin's own limit goes down first, so that nothing takes the space in between.
  bytes="$(size_bytes "$disk")"
  disk_lock
  grant_disk default "$bytes" || exit 1
  err="$(disk_facts="$(awk -F'\t' -v OFS='\t' -v more="$bytes" -v g="$project" '
    $1 == "grant" && $2 == "default" && $3 == g { more -= $5 } $1 == "disk" && $2 == "default" && $3 == g { more -= $11 }
    $1 == "wall" && $2 == "default" { $3 = sprintf("%.0f", more > 0 ? $3 - more : $3) } { print }' <<<"$disk_facts")"; disk_wall 2>&1)" \
    || case "$err" in *"maximum aggregate"*) echo "box grant: something else took the disk space just now: ${err##*$'\n'}" >&2; exit 1 ;; esac
  if ! err="$(incus project set "$project" limits.disk="$bytes" </dev/null 2>&1)"; then
    echo "box grant: could not set limits.disk=$disk on $project: $err" >&2; exit 1
  fi
  disk_unlock
  echo "disk: $user's boxes and disks may take $disk on the pool 'default'"
fi

# 6c. Caps (#283): the project's own limits.* — 'none' unsets. Incus then
# refuses any instance that does not set limits.cpu/limits.memory itself or
# by profile; 'box new' always stamps both, and so must a tool's profiles.
for c in "memory:$cap_memory" "cpu:$cap_cpu" "instances:$cap_instances"; do
  k="limits.${c%%:*}"; v="${c#*:}"
  [ -n "$v" ] || continue
  if [ "$v" = none ]; then
    incus project unset "$project" "$k" </dev/null 2>/dev/null || true
    echo "caps: $k unset"
  elif ! err="$(incus project set "$project" "$k=$v" </dev/null 2>&1)"; then
    echo "box grant: could not set $k=$v on $project: $err" >&2
    echo "  (Incus refuses a cap below what the project already uses — see: incus project info $project)" >&2
    exit 1
  else
    echo "caps: $k=$v"
  fi
done

if [ "$service" -eq 1 ]; then
  # No host paths for a service (#281): managed volumes only. An instance that
  # already carries a host-path disk blocks this — say which way out.
  if ! err="$(incus project set "$project" restricted.devices.disk=managed 2>&1 </dev/null)"; then
    echo "box grant --service: could not limit $project to managed disks:" >&2
    echo "  $err" >&2
    echo "  (an instance with a host-path disk blocks this — remove the device or the instance, then re-run)" >&2
    exit 1
  fi
  echo "disks: managed volumes only (a service never mounts host paths)"
  # The marker that tells a service grant from a person's (revoke reads it
  # with #285; tools such as gig check it before they act).
  incus project set "$project" user.box.service=true </dev/null
  echo "service: $project marked as a service grant"
  if [ "$preexisting" -eq 1 ]; then
    echo "service: $project existed before this grant — every step above re-hardened it"
  fi
fi

# 7. The placement contract itself, installed into their project. Created if
# missing, refreshed unconditionally — same convergence discipline as
# setup-host's own profile handling, so a box upgrade propagates by re-run.
incus --project "$project" profile show box-profile >/dev/null 2>&1 </dev/null \
  || incus --project "$project" profile create box-profile >/dev/null </dev/null
# The shipped profile roots on 'default'. A grant pool (#282) takes its place in
# the one edit, so that no failure leaves the tenant on the shared pool (#318).
# Read back from the project's marker, so a re-run WITHOUT --pool keeps it. A
# read that fails ends the grant: taken for "no pool", it would put the tenant on
# the shared one (#312).
grant_pool="$(incus project get "$project" user.box.pool </dev/null)"
# 7b. The pools that the project may use, by name: its own, or 'default' (#340). Any
# other is closed and hidden, one that is made later too, and a name whose pool is gone
# blocks nothing (#348). Incus refuses a list without a pool that a profile roots on, and
# a profile on a pool that is not listed (#317). So both are listed until the profiles
# have moved, and a run that ends in between leaves no more than that open.
only_pools() {   # only_pools <pool...>
  local err
  err="$(incus project set "$project" restricted.storage-pools.access="$(IFS=,; echo "$*")" 2>&1 </dev/null)" || {
    echo "box grant: could not confine $project to pool '$1': $err" >&2
    echo "  (something of $project's lives on another pool — move or delete it, then re-run)" >&2
    exit 1; }
}
roots=()
for prof in default box-profile; do
  root="$(incus --project "$project" profile device get "$prof" root pool 2>/dev/null </dev/null)" || continue
  [ -z "$root" ] || roots+=("$root")
done
only_pools "${grant_pool:-default}" ${roots[@]+"${roots[@]}"}
profile_update "$project" "$(sed "s/^    pool: default\$/    pool: ${grant_pool:-default}/" "$here/profiles/box-profile.yaml")"
if [ -n "$grant_pool" ]; then
  echo "profile: box-profile installed in $project, rooted on $grant_pool"
else
  echo "profile: box-profile installed in $project"
fi

: "${grant_pool:=default}"
# incus-user roots the default profile on 'default'.
if incus --project "$project" profile device get default root pool >/dev/null 2>&1 </dev/null \
   && ! err="$(incus --project "$project" profile device set default root pool="$grant_pool" 2>&1 </dev/null)"; then
  echo "box grant: could not move $project's default profile to pool '$grant_pool': $err" >&2; exit 1
fi
only_pools "$grant_pool"
echo "pool: $project confined to $grant_pool (every other pool is closed to it)"
# And the limits of the admin's own project: a new pool is not open to it either, and
# one that is gone leaves no limit behind (#348).
err=""
if disk_lock && disk_load "" && disk_facts="$(disk_sums "")" && err="$(disk_wall 2>&1)"; then :
else echo "WARNING: Incus did not take the disk limits of the default project (see: box doctor): ${err:-it does not say how much there is}" >&2
fi
disk_unlock

# A revoke has taken their project out of the certificate.
user_cert "$uid" "[\"$project\"]" || { echo "box grant: Incus did not open $project to $user's certificate" >&2; exit 1; }
# Prove the grant from the USER's side of the socket — the only side that
# matters. This catches the failure the steps above cannot see one at a time:
# a converged project the user still cannot reach.
run_as_incus 30 --project "$project" profile show box-profile >/dev/null 2>&1 \
  || { echo "box grant: converged, but $user cannot reach $project's box-profile profile through incus-user — check journalctl -u incus-user" >&2; exit 1; }

# 7c. Sharing (#287). The group may run box — only box, the global install's
# stable path — as this service, and nothing else: no shell, no other command.
# The sudoers drop-in is validated by visudo before it is moved into place, so
# a bad write can never break sudo for the host. The share record beside it is
# world-readable on purpose: 'box --as' reads it to tell a refused user which
# group to join, and sudoers itself is root's to read.
#
# After every step that can fail: a share that stood before this run is
# then never touched by a failed one (#318).
if [ -n "$share_group" ]; then
  install -d -m 0755 "$share_dir"
  printf '%s\n' "$share_group" > "$tmp_record"
  chmod 0644 "$tmp_record"
  printf '# Written by box grant --share (#287); removed by --unshare and revoke.\n%%%s ALL=(%s) NOPASSWD: %s\n' "$share_group" "$user" "$share_bin" \
    > "$tmp_rule"
  chmod 0440 "$tmp_rule"
  if ! visudo -cf "$tmp_rule" >/dev/null 2>&1; then
    echo "box grant --share: the sudoers rule did not validate (visudo -cf) — nothing written" >&2; exit 1
  fi
  # The record FIRST: revoke and doctor key on it, so a rule can never be live
  # without one.
  sync -- "$tmp_record" "$tmp_rule"
  mv -f -- "$tmp_record" "$share_dir/$user"
  mv -f -- "$tmp_rule" "$sudoers_d/box-share-$user"
  echo "share: '$share_group' may act as $user through 'box --as $user …' (box only, never a shell)"
  {
    echo "box: ============================== WARNING =============================="
    echo "box: everyone in '$share_group' holds EVERYTHING put inside $user's boxes:"
    echo "box: agent logins, git credentials, SSH keys, shell history — whatever"
    echo "box: anyone left there. A shared box is shared all the way down."
    echo "box: share only what that whole group may hold."
    echo "box: ====================================================================="
  } >&2
fi

trap - EXIT   # converged and verified: the grant stands
cleanup_home

# 8. The socket (#350, #354). From here on, and not before, the user reaches their project.
set_connect "$uid" yes || { echo "box grant: all is set, but incus-user's socket did not open for $user (see: box doctor). Fix the cause and re-run" >&2; exit 1; }
echo "access: $user may open incus-user's socket. It counts at once, without a new login"
if [ "$service" -eq 1 ]; then
  echo "granted: service $user has its own project $project (boxnet-only, managed disks, box-profile)."
  echo "         It reaches it through incus-user's socket (unix.socket.user) with project=$project;"
  echo "         a Go client needs no config directory."
  exit 0
fi
if [ "$admin_member" -eq 1 ]; then
  # The honest version of what the old refusal was gesturing at. The project
  # is real, converged and theirs — that is what they were missing and what
  # this run supplied. What it is NOT is confinement, in two distinct ways
  # that both come from incus-admin winning at the socket, and both belong in
  # the output rather than in a hard exit:
  #   · nothing here binds them. Every restriction converged above describes
  #     project $project; the default project and every other user's instances
  #     stay one flag away, and no setting inside $project can say otherwise
  #     while they hold that group.
  #   · nothing here even routes them, yet. Their unpinned CLI resolves to the
  #     writable daemon socket and so to the DEFAULT project (the socket rule
  #     cited at step 2), so their 'box new' still lands beside the other
  #     admins' until they either drop incus-admin — at which point this
  #     project becomes their automatic home, no re-run needed — or pin
  #     INCUS_SOCKET at incus-user by hand.
  # That "no re-run needed" is a real promise because step 8 opened incus-user's socket
  # to them (#101): without incus-admin their client falls back to it.
  echo "granted: $user has their own converged project $project (boxnet-only, snapshots, backups, box-profile)."
  echo "         CAVEAT — $user is in 'incus-admin', which wins at the socket: this is a"
  echo "         DEFAULT PLACEMENT, not a confinement. They can reach the default project and"
  echo "         every other user's instances whenever they choose to."
  echo "         And until incus-admin goes, their own 'box' commands keep landing in the DEFAULT"
  echo "         project — the admin socket is the one their client picks. To make $project theirs"
  echo "         for real:  gpasswd -d $user incus-admin   (no re-grant needed:"
  echo "         their client falls straight back to incus-user and $project is already ready)."
  echo "         'box revoke $user' unwinds this; it cannot touch their admin access."
else
  echo "granted: $user has the restricted tier — their 'box new' lands on the hardened boxnet."
  echo "         (their boxes are theirs alone; 'box revoke $user' takes the tier back)"
fi
