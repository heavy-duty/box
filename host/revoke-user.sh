#!/usr/bin/env bash
# box revoke <user> [--purge] — take the restricted tier back (#74).
#
# Two strengths, deliberately:
#   · bare revoke closes incus-user's socket to the user — the only path their
#     certificate can travel — while their project and boxes stay intact (and their
#     boxes stay RUNNING: revoking a person does not kill their workloads).
#     'box grant' restores everything untouched.
#   · --purge also deletes what the tier created: their boxes, their images,
#     their project, the private bridge, the trust-store certificate, the
#     incus-user state. Irreversible, so it asks first.
set -euo pipefail

usage() { echo "usage: box revoke <user> [--purge [--purge-pool]] [--force] [--yes]" >&2; exit 2; }

# --force and --purge-pool belong to SERVICE grants (#285): --force overrides
# the running-unit refusal, --purge-pool also deletes the grant's own pool
# (#282), which a plain --purge keeps.
user=""; purge=0; purge_pool=0; force=0; yes="${BOX_YES:-}"
for a in "$@"; do
  case "$a" in
    --purge) purge=1 ;;
    --purge-pool) purge_pool=1 ;;
    --force) force=1 ;;
    --yes) yes=1 ;;
    -*) usage ;;
    *) [ -z "$user" ] || usage; user="$a" ;;
  esac
done
[ -n "$user" ] || usage
if [ "$purge_pool" -eq 1 ] && [ "$purge" -eq 0 ]; then
  echo "box revoke: --purge-pool goes with --purge (the pool can only go once the project has)" >&2; exit 2
fi

# shellcheck source=SCRIPTDIR/as-root.sh
. "$(dirname "$0")/as-root.sh"
as_root "$0" ${yes:+--yes} "$@"
# shellcheck source=SCRIPTDIR/record.sh
. "$(dirname "$0")/record.sh"
[ -n "${BOX_EVERYTHING:-}" ] || no_uninstall   # which calls this one itself

getent passwd "$user" >/dev/null || { echo "box revoke: no such user: $user" >&2; exit 1; }
uid="$(id -u "$user")"
project="user-$uid"
# incus-user's own naming rule, mirrored exactly: the bridge is incusbr-<uid>
# unless that would not fit in an interface name (15 chars), then user-<uid>.
bridge="incusbr-$uid"
[ "${#bridge}" -gt 15 ] && bridge="user-$uid"

# What Incus does not say is not a "no" (#312).
# shellcheck source=SCRIPTDIR/incus.sh
. "$(dirname "$0")/incus.sh"
# shellcheck source=SCRIPTDIR/disk.sh
. "$(dirname "$0")/disk.sh"
# shellcheck source=SCRIPTDIR/running.sh
. "$(dirname "$0")/running.sh"
# shellcheck source=SCRIPTDIR/user-socket.sh
. "$(dirname "$0")/user-socket.sh"
answers=1
projects="$(incus project list -f csv -c n 2>/dev/null)" && grep -qE '^default( |$)' <<<"$projects" || answers=""
has_project() { grep -qE "^$project( |\$)" <<<"$projects"; }
stopped() { echo "box revoke: $1. The purge is NOT complete: run the same command again" >&2; exit 1; }

# A SERVICE grant (#281's marker) is revoked differently (#285): its daemon
# must drain first (gig deregisters its runners on stop), every profile and
# custom volume a tool made goes with --purge, and the grant's pool stays
# unless --purge-pool says otherwise.
service=0; grant_pool=""
if [ -n "$answers" ] && has_project; then
  marker="$(incus project get "$project" user.box.service)" || answers=""
  [ "$marker" != true ] || service=1
  grant_pool="$(incus project get "$project" user.box.pool)" || answers=""
fi
# The grant pool is found by its OWN marker (user.box.grant=user-<uid>), not only
# through the project: a purge that removed the project and then failed to
# delete the pool must still be able to finish on a re-run (#282, #285).
if [ -n "$answers" ] && [ -z "$grant_pool" ]; then
  pools="$(ask "storage-pools?recursion=1" name config/user.box.grant)" || answers=""
  while IFS="$S" read -r p_ owner; do
    if [ "$owner" = "$project" ]; then grant_pool="$p_"; break; fi
  done <<<"$pools"
fi
if [ -z "$answers" ]; then
  if [ "$purge" -eq 1 ]; then
    echo "box revoke: Incus does not answer, or not to you (see: incus project list). Nothing was purged." >&2
    echo "       This works without Incus, and takes $user's access alone:  box revoke $user" >&2
    exit 1
  fi
  echo "NOTE: Incus does not answer, so this did not look whether $user is a service with running" >&2
  echo "      units, or what $user has in Incus. Their access is taken all the same." >&2
fi
# Not where the project is gone or unknown: that may be a second run (#312).
if [ -n "$answers" ] && has_project && [ "$service" -eq 0 ] && [ "$force" -eq 1 ]; then
  echo "box revoke: --force is for service grants (it overrides the running-unit refusal); $project is not one" >&2; exit 2
fi
if [ "$service" -eq 1 ]; then
  # The units running AS the service, by systemd's own attribution (ps' unit
  # column), not by name: a service whose unit is named for its engine
  # (garm.service run as 'gig') is still found. The user's own systemd manager
  # and login scopes are not the service.
  # shellcheck disable=SC2009  # pgrep cannot print a process's systemd unit
  units="$(ps -o unit= -u "$user" 2>/dev/null | grep -E '\.service$' | grep -v '^user@' | sort -u || true)"
  if [ -n "$units" ]; then
    if [ "$force" -eq 0 ]; then
      echo "box revoke: $user is a service and these units still run as it — stop them first, so it drains:" >&2
      printf '  %s\n' "${units//$'\n'/$'\n'  }" >&2
      echo "  (systemctl stop ${units//$'\n'/ } — or --force to revoke under it anyway)" >&2
      exit 1
    fi
    echo "WARNING: --force — revoking $user while ${units//$'\n'/ } still run as it. It will not drain, and a unit"
    echo "         with Restart=always comes straight back — stop it (systemctl stop) rather than force through it:"
    echo "         whatever it registered elsewhere (CI runners, say) stays registered until cleaned by hand."
  fi
fi

# What uses a pool, a line each, from its 'incus storage show'.
pool_refs() { sed -n 's|^ *- /1\.0/|/1.0/|p'; }
if [ "$purge_pool" -eq 1 ] && [ -z "$grant_pool" ] && ! has_project; then
  echo "purge: $user has no grant pool any more"; purge_pool=0   # a second run
fi
if [ "$purge_pool" -eq 1 ]; then
  [ -n "$grant_pool" ] || { echo "box revoke: $project has no grant pool to purge" >&2; exit 2; }
  owner="$(incus storage get "$grant_pool" user.box.grant)" || { echo "box revoke: cannot read pool $grant_pool. Nothing was purged." >&2; exit 1; }
  [ "$owner" = "$project" ] || { echo "box revoke: pool $grant_pool is not $user's grant pool (user.box.grant=${owner:-unset}) — not deleting it" >&2; exit 1; }
  # Refused BEFORE anything is purged: a pool something else uses would leave
  # the purge half-done at the last step.
  # Image entries are CACHES, not users: minting on a pool leaves the image's
  # volume there, and every project holding that image fingerprint lists it
  # (measured in the rehearsal). They are dropped before the pool goes.
  pool_show="$(incus storage show "$grant_pool")" || { echo "box revoke: cannot read pool $grant_pool. Nothing was purged." >&2; exit 1; }
  pool_used="$(pool_refs <<<"$pool_show")"
  foreign="$(grep -v "project=$project\(&\|\$\)" <<<"$pool_used" | grep -v '^/1\.0/images/' || true)"
  if [ -n "$foreign" ]; then
    echo "box revoke: pool $grant_pool is used outside $project — refusing --purge-pool:" >&2
    printf '  %s\n' "${foreign//$'\n'/$'\n'  }" >&2; exit 1
  fi
fi
if [ "$purge" -eq 1 ] && [ -e "${BOX_GPU_ROOT:-}/etc/box/gpu.lock" ] && has_project; then   # where 'box gpu' was used
  # The purge pulls the plug on every box, and a card cut off like that may not work
  # again until the host restarts.
  held="$(bash "$(dirname "$0")/gpu.sh" holders)" || { echo "box revoke: Incus does not say which boxes have a graphics card. Nothing was purged." >&2; exit 1; }
  held="$(awk -F'|' -v p="$project" '$1 == p && $6 != "" { print $2 }' <<<"$held" | sort -u | paste -sd' ')"
  if [ -n "$held" ]; then
    echo "box revoke: $held in $project has a graphics card or PCI device. Take it off first (see: box gpu), then run this again. Nothing was purged." >&2
    exit 1
  fi
fi
if [ "$purge" -eq 1 ]; then
  # An extra disk outlives its box, so it is easily forgotten (#340).
  if has_project; then
    if disk_load ""; then
      disk_facts="$(disk_sums "")"
      awk -F'\t' '$1 == "away" { print "pool " $2 " " $3 ". Disks on it are not named here" }' <<<"$disk_facts"
      while IFS=$'\t' read -r p_ name size; do
        [ "$size" != - ] || size=0
        [ -z "$name" ] || echo "this deletes the disk $(plain "$name") too: $(disk_human "$size"), on pool $p_"
      done < <(awk -F'\t' -v g="$project" '$1 == "disk" && $3 == g && $9 != "root" { print $2 "\t" $8 "\t" $11 }' <<<"$disk_facts")
    fi
  fi
  # Destructive and irreversible: a TTY to ask on, or --yes, or refuse —
  # the same non-interactive contract as install.sh.
  if [ -z "$yes" ]; then
    if [ -t 0 ]; then
      printf 'box revoke: delete ALL of %s'\''s boxes, images and their project %s? this cannot be undone. [y/N] ' "$user" "$project"
      # EOF (Ctrl-D) is an answer too, and it is a refusal. Unguarded, 'read'
      # returns non-zero and errexit ends the run right here — before the
      # 'case' below can name the abort, so the most destructive prompt box
      # has would go silent at the moment it asked (#111).
      read -r reply || { echo "box revoke: aborted." >&2; exit 1; }
      case "$reply" in y|Y|yes|YES|Yes) : ;; *) echo "box revoke: aborted." >&2; exit 1 ;; esac
    else
      echo "box revoke: refusing to --purge without a terminal to confirm on. --yes (or BOX_YES=1) means yes." >&2
      exit 2
    fi
  fi
fi

# The socket, first — access ends even if a purge step below trips. By user, so no old
# session, no 'sg' and no file with the setgid bit gets past it (#354).
had_access=0
! may_connect "$uid" || had_access=1
rc=0; set_connect "$uid" no || rc=$?
case "$rc" in
  0) ;;
  2) echo "box revoke: incus-user's socket is closed to $user now, but $user_list could not be written, so its next start lets them in again. Nothing else was changed. Run this again once that is right" >&2; exit 1 ;;
  *) echo "box revoke: incus-user's socket did NOT close, so $user still has access. Nothing was changed (see: box doctor)" >&2; exit 1 ;;
esac
if [ "$had_access" -eq 1 ]; then echo "access: incus-user's socket is closed to $user, in every session"
else echo "access: incus-user's socket was closed to $user before this"; fi
# A connection that is open already loses its project.
if [ -n "$answers" ]; then user_cert "$uid" '[]'; else false; fi ||
  echo "WARNING: Incus did not take $user's certificate back. A connection of theirs that is open goes on until it ends" >&2

# 'incus-admin' opens the daemon and is not this script's to remove (#99).
admin_member=0
if [[ " $(id -nG "$user") " == *" incus-admin "* ]]; then
  admin_member=1
fi

# Say it once, plainly, before either path's summary: for an admin member the
# step above closed nothing, so nothing this script does — including
# --purge — ends their access to the daemon. Only the admin group itself does.
if [ "$admin_member" -eq 1 ]; then
  echo "NOTE: $user is in 'incus-admin' and keeps FULL access to every project on this host"
  echo "      regardless of what follows. To actually lock them out:  gpasswd -d $user incus-admin"
fi

# A shared tenant's sudoers rule and share record (#287) go with ANY revoke:
# the tier is what they gave a group access to. Before any process is ended, as
# with the rule members can start new ones (#318).
sudoers_d="${BOX_SUDOERS_D:-/etc/sudoers.d}"; share_dir="${BOX_SHARE_DIR:-/etc/box/shares}"
# Keyed on the world-readable record the grant writes beside the rule, so a
# revoke with nothing to remove makes no privileged call to find that out.
if [ -e "$share_dir/$user" ]; then
  # The rule first: if that fails, the record stays, and a second run tries again.
  rm -f -- "$sudoers_d/box-share-$user"
  rm -f -- "$share_dir/$user"
  echo "share: removed — 'box --as $user' refuses everyone now"
fi
dead_shares

# Whose processes no text here says to end: those of an admin.
own=0; if [ "$admin_member" -eq 1 ] || [ "$user" = "${SUDO_USER:-}" ]; then own=1; fi
if [ "$purge" -eq 0 ] && pgrep -u "$user" >/dev/null 2>&1; then
  echo "NOTE: $user has live processes. A 'box shell' or 'box exec' among them goes on until it ends.$([ "$own" -eq 1 ] || echo " To end them now:")"
  [ "$own" -eq 1 ] || echo "      sudo pkill -u $user"   # loginctl knows only those of a login (#364)
fi

if [ "$purge" -eq 0 ]; then
  if has_project; then
    echo "kept: project $project and its boxes (still running — revoking a person does not kill their workloads)"
    if [ "$admin_member" -eq 1 ]; then
      # "restores access" would be the wrong promise here: no access was lost.
      echo "      'box revoke $user --purge' deletes them; 'box grant $user' re-converges the project"
    else
      echo "      'box revoke $user --purge' deletes them; 'box grant $([ "$service" -eq 0 ] || echo "--service ")$user' restores access"
    fi
  fi
  if [ "$admin_member" -eq 1 ]; then
    # Not "revoked": their access to this host was never riding on incus-user's socket.
    if [ "$had_access" -eq 1 ]; then
      echo "partial: closed incus-user's socket to $user, which 'box grant' opened."
      echo "         $user is NOT locked out: 'incus-admin' still opens every project on this host."
    else
      echo "no-op: $user had no grant's access and holds the admin tier via 'incus-admin' — nothing was taken."
    fi
    echo "       to remove their access:      gpasswd -d $user incus-admin"
    echo "       to remove the project 'box grant' provisioned for them:  box revoke $user --purge"
    exit 0
  fi
  echo "revoked: $user no longer has the restricted tier."
  exit 0
fi

# --purge: unmake what the tier made, in one call to Incus. Its user can put much there
# that a delete one by one stops at: a box with delete protection, a bucket, a volume that
# the project's default profile has.
why=""
if has_project; then
  list="$(incus --project "$project" list --format csv --columns n)" || stopped "Incus did not list the boxes of $project"
  # Incus would lose track of snapshots, and then the project cannot be deleted (#362). Only
  # now, as a user who still has access can begin one export after another (#363).
  does="$(incus_does "$project" read)" || why="Incus does not say whether it is at work on a box of $user"
  [ -z "$does" ] || why="Incus is ${does//$'\n'/, }, and would lose track of snapshots"
  if [ -n "$why" ]; then
    echo "box revoke: $why, so nothing of $project was deleted.$([ "$admin_member" -eq 1 ] || echo " $user is locked out already, and can begin nothing new.")" >&2
    echo "  When that has ended (see: incus operation list --project $project):  box revoke $user --purge$([ "$purge_pool" -eq 0 ] || echo " --purge-pool")$([ "$force" -eq 0 ] || echo " --force")" >&2
    if [[ "$does" = *exporting* ]]; then
      # With nothing of theirs running, it is an admin who exports their box.
      who="$user"; [ "$own" -eq 0 ] && pgrep -u "$user" >/dev/null 2>&1 || who=-
      echo "  $(how_to_end "$who")." >&2
    fi
    [ "$admin_member" -eq 1 ] || echo "  Or to let them in again:  box grant $([ "$service" -eq 0 ] || echo "--service ")$user" >&2
    exit 1
  fi
  echo "purge: deleting $project and all that is in it${list:+, with the boxes ${list//$'\n'/ }}"
  delete_project "$project" || stopped "could not delete $project"
  echo "purge: project $project removed"
fi

# The grant's pool (#282): kept unless asked, because it may hold what an
# operator wants back; checked unshared before anything was deleted, above.
if [ -n "$grant_pool" ]; then
  if [ "$purge_pool" -eq 1 ]; then
    # The image caches on the pool, by fingerprint — Incus recreates one on
    # demand wherever that image is next used, so dropping it loses nothing.
    while IFS= read -r ref; do
      case "$ref" in /1.0/images/*) ;; *) continue ;; esac
      fp="${ref#/1.0/images/}"; fp="${fp%%\?*}"
      incus storage volume delete "$grant_pool" "image/$fp" >/dev/null 2>&1 || true
    done < <(incus storage show "$grant_pool" | pool_refs | sort -u)
    # Under the lock, or another box command sets the limit of the default project anew
    # in between (#348).
    disk_lock
    drop_limits "$grant_pool" || stopped "a limit on $grant_pool stayed"
    incus storage delete "$grant_pool" \
      || stopped "could not delete pool $grant_pool (incus storage show $grant_pool)"
    disk_unlock
    echo "purge: grant pool $grant_pool removed"
  else
    echo "kept: grant pool $grant_pool ('box revoke $user --purge --purge-pool' deletes it)"
  fi
fi

if incus network delete "$bridge" >/dev/null 2>&1; then
  echo "purge: private bridge $bridge removed"
fi
# One that a power cut left half made in the grant: Incus forgets it, and leaves the bridge
# up with its dnsmasq (#364).
if [[ "$(incus network show "$bridge" 2>/dev/null </dev/null)" == *$'\nmanaged: false'* ]]; then
  pkill -f "^dnsmasq .*--interface=$bridge " || true
  ip link delete "$bridge" || stopped "could not delete the bridge $bridge"
  echo "purge: the bridge $bridge was still up without Incus, and is removed"
fi

# The trust-store certificate incus-user minted for them. Named, not guessed:
# incus-user calls it incus-user-<uid>.
list="$(incus config trust list --format csv --columns nf)" || stopped "Incus did not list its certificates"
while IFS=, read -r name fp _; do
  [ "$name" = "incus-user-$uid" ] || continue
  incus config trust remove "$fp" && echo "purge: trust-store certificate $name removed"
done <<<"$list"

# incus-user's per-user client state (their key pair). Removed so a future
# re-grant starts clean instead of trusting a key the purge revoked.
if [ -d "/var/lib/incus/users/$uid" ]; then
  # The running incus-user caches this uid's state and resets every one of
  # its connections until it restarts (measured: a re-grant right after a
  # purge failed with "connection reset by peer"). So stop the service FIRST
  # (never the socket; activation starts a fresh one on the next connection),
  # then remove the state. The cost, said out loud: every restricted user's
  # IN-FLIGHT incus-user stream drops — an open 'box shell' included; new
  # commands reconnect on their own.
  if systemctl is-active --quiet incus-user.service 2>/dev/null; then
    echo "purge: restarting incus-user (it caches uid $uid's state) — other users' open box shell/exec sessions drop; new commands reconnect"
    systemctl stop incus-user.service 2>/dev/null || true
  fi
  rm -rf "/var/lib/incus/users/$uid"
  echo "purge: incus-user state for uid $uid removed"
fi

# Assert absence rather than trusting exit codes — the wipe.sh discipline.
# The certificate included: its removal above is set -e-exempt (left of &&),
# and a promise the header makes is a promise this block checks. The
# incus-user state directory too — it was purged for releases without being
# re-checked, which is exactly the gap this block exists to close.
# The trust store is read into a capture rather than piped into a reader that
# stops at its first match — #102's shape, and this file is `set -euo pipefail`
# already, so unlike drill/wipe.sh (#107) nothing but the writer's size is
# holding it. A reader that exits early SIGPIPEs incus mid-table and the
# pipeline yields 141; sitting left of `&&` that is also set -e-exempt, so it
# would read as "no leftover cert" on a host that still trusts the revoked
# user's certificate and the purge would report success. Fail-open, on the
# cleanup path whose entire job is to prove access is gone.
# Un-racy in practice today — the trust store is small and likely one write —
# so this is defensive, not a live defect. Captured so it cannot become one.
# Each read has to succeed: what Incus does not say is not gone (#312).
projects="$(incus project list -f csv -c n)" || stopped "Incus did not say whether $project is gone"
nets="$(incus network list -f csv)" || stopped "Incus did not say whether $bridge is gone"
trust_csv="$(incus config trust list --format csv --columns nf)" || stopped "Incus did not say whether $user's certificate is gone"

leftover=""
has_project && leftover="$leftover $project"
grep -q "^$bridge," <<<"$nets" && leftover="$leftover $bridge"
# Leading newline so the first CSV row anchors like the `^` this replaces.
[[ $'\n'"$trust_csv" == *$'\n'"incus-user-$uid,"* ]] \
  && leftover="$leftover cert:incus-user-$uid"
[ ! -d "/var/lib/incus/users/$uid" ] \
  || leftover="$leftover /var/lib/incus/users/$uid"
if [ -n "$leftover" ]; then
  echo "box revoke: purge INCOMPLETE — still present:$leftover" >&2
  exit 1
fi

if [ "$admin_member" -eq 1 ]; then
  # "is out" would be false: the purge unmade the provisioning, and their
  # incus-admin membership — untouched by design, it is not this script's to
  # take — still opens every project on the host, including a fresh one they
  # can build by hand a second from now.
  echo "purged: everything 'box grant' created for $user is gone — but $user is NOT out."
  echo "        'incus-admin' still gives them the whole daemon:  gpasswd -d $user incus-admin"
else
  echo "revoked: $user is out, and everything the tier created is gone."
fi
