#!/usr/bin/env bash
# box revoke <user> [--purge] — take the restricted tier back (#74).
#
# Two strengths, deliberately:
#   · bare revoke removes the user from the 'incus' group. That closes the
#     socket — the only path their certificate can travel — so access ends at
#     their next login, while their project and boxes stay intact (and their
#     boxes stay RUNNING: revoking a person does not kill their workloads).
#     'box grant' restores everything untouched.
#   · --purge also deletes what the tier created: their boxes, their images,
#     their project, the private bridge, the trust-store certificate, the
#     incus-user state. Irreversible, so it asks first.
set -euo pipefail

usage() { echo "usage: box revoke <user> [--purge [--purge-pool]] [--force]" >&2; exit 2; }

# --force and --purge-pool belong to SERVICE grants (#285): --force overrides
# the running-unit refusal, --purge-pool also deletes the grant's own pool
# (#282), which a plain --purge keeps.
user=""; purge=0; purge_pool=0; force=0
for a in "$@"; do
  case "$a" in
    --purge) purge=1 ;;
    --purge-pool) purge_pool=1 ;;
    --force) force=1 ;;
    -*) usage ;;
    *) [ -z "$user" ] || usage; user="$a" ;;
  esac
done
[ -n "$user" ] || usage
if [ "$purge_pool" -eq 1 ] && [ "$purge" -eq 0 ]; then
  echo "box revoke: --purge-pool goes with --purge (the pool can only go once the project has)" >&2; exit 2
fi

if [ "$(id -u)" -eq 0 ]; then
  SUDO=""
elif command -v sudo >/dev/null 2>&1; then
  SUDO="sudo"
else
  echo "ERROR: box revoke needs root and 'sudo' was not found." >&2
  exit 1
fi
# shellcheck source=SCRIPTDIR/interrupt.sh
. "$(dirname "$0")/interrupt.sh"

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
# The grant pool is found by its OWN marker (user.box.grant=<user>), not only
# through the project: a purge that removed the project and then failed to
# delete the pool must still be able to finish on a re-run (#282, #285).
if [ -n "$answers" ] && [ -z "$grant_pool" ]; then
  pools="$(incus storage list --format csv -c n)" || answers=""
  for p_ in $pools; do
    owner="$(incus storage get "$p_" user.box.grant)" || { answers=""; break; }
    if [ "$owner" = "$user" ]; then grant_pool="$p_"; break; fi
  done
fi
if [ -z "$answers" ]; then
  if [ "$purge" -eq 1 ]; then
    echo "box revoke: Incus does not answer, or not to you (see: incus project list). Nothing was purged." >&2
    echo "       This works without Incus, and takes $user's access alone:  box revoke $user" >&2
    exit 1
  fi
  echo "NOTE: Incus does not answer, so this did not look whether $user is a service with running" >&2
  echo "      units, or what $user has in Incus. The group is taken all the same." >&2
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
  [ "$owner" = "$user" ] || { echo "box revoke: pool $grant_pool is not $user's grant pool (user.box.grant=${owner:-unset}) — not deleting it" >&2; exit 1; }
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
if [ "$purge" -eq 1 ]; then
  # Destructive and irreversible: a TTY to ask on, or BOX_YES=1, or refuse —
  # the same non-interactive contract as install.sh.
  if [ -z "${BOX_YES:-}" ]; then
    if [ -t 0 ]; then
      printf 'box revoke: delete ALL of %s'\''s boxes, images and their project %s? this cannot be undone. [y/N] ' "$user" "$project"
      # EOF (Ctrl-D) is an answer too, and it is a refusal. Unguarded, 'read'
      # returns non-zero and errexit ends the run right here — before the
      # 'case' below can name the abort, so the most destructive prompt box
      # has would go silent at the moment it asked (#111).
      read -r reply || { echo "box revoke: aborted." >&2; exit 1; }
      case "$reply" in y|Y|yes|YES|Yes) : ;; *) echo "box revoke: aborted." >&2; exit 1 ;; esac
    else
      echo "box revoke: refusing to --purge without a terminal to confirm on. BOX_YES=1 means yes." >&2
      exit 2
    fi
  fi
fi

# An incus-admin member is the mirror of grant's #99 case. 'box grant' DOES
# put them in 'incus' — not for privilege, but because incus-user's socket is
# a file owned by that group (#101) — so revoke has a real membership to take
# back here. What it does not have is a lockout: 'incus-admin' opens the
# daemon and is not this script's to remove, so "revoked" would still be the
# script claiming something it did not perform. Recorded here, spoken below.
admin_member=0
groups="$(id -nG "$user")"
if [[ " $groups " == *" incus-admin "* ]]; then
  admin_member=1
fi

# The group, first — access ends even if a purge step below trips.
dropped_group=0
if [[ " $groups " == *" incus "* ]]; then
  $SUDO gpasswd -d "$user" incus >/dev/null
  dropped_group=1
  if [ "$admin_member" -eq 1 ]; then
    echo "group: removed $user from 'incus' — that membership was incus-user's socket key, which"
    echo "       'box grant' added. It is NOT their daemon access: 'incus-admin' is untouched here"
  else
    echo "group: removed $user from 'incus'"
  fi
elif [ "$admin_member" -eq 1 ]; then
  echo "group: $user is not in 'incus' — nothing here to take; their socket access is 'incus-admin', which this does not touch"
else
  echo "group: $user was not in 'incus'"
fi

# Say it once, plainly, before either path's summary: for an admin member the
# group step above closed nothing, so nothing this script does — including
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
  $SUDO rm -f -- "$sudoers_d/box-share-$user"
  $SUDO rm -f -- "$share_dir/$user"
  echo "share: removed — 'box --as $user' refuses everyone now"
fi

# Supplementary groups are fixed AT LOGIN: the database change above does
# nothing to a session the user already holds — a leftover tmux keeps the
# socket until it dies. For a bare revoke that is an honest warning. For
# --purge it is a hole: a stale-group process can touch incus-user AFTER the
# purge and lazily recreate the project with incus-user's stock defaults —
# the unhardened NAT bridge, un-narrowed — which is strictly worse than the
# granted state this script is unwinding. So --purge terminates the user's
# sessions first (it is already the destructive, confirmed path), and a bare
# revoke says out loud what it did not do.
if pgrep -u "$user" >/dev/null 2>&1; then
  if [ "$purge" -eq 1 ]; then
    echo "sessions: $user has live processes — terminating them (a stale session could recreate the project, unhardened, after the purge)"
    $SUDO loginctl terminate-user "$user" 2>/dev/null || true
    $SUDO pkill -u "$user" 2>/dev/null || true
    sleep 1
    $SUDO pkill -9 -u "$user" 2>/dev/null || true
    if pgrep -u "$user" >/dev/null 2>&1; then
      echo "box revoke: could not terminate $user's processes — refusing to purge under them" >&2
      echo "            (they retain the socket until those sessions end, and could recreate the project)" >&2
      exit 1
    fi
  else
    echo "WARNING: $user has live sessions, and group membership is read at login —"
    echo "         those sessions keep the socket until they end. To end them now:"
    echo "         sudo loginctl terminate-user $user"
  fi
fi

if [ "$purge" -eq 0 ]; then
  if has_project; then
    echo "kept: project $project and its boxes (still running — revoking a person does not kill their workloads)"
    if [ "$admin_member" -eq 1 ]; then
      # "restores access" would be the wrong promise here: no access was lost.
      echo "      'box revoke $user --purge' deletes them; 'box grant $user' re-converges the project and the membership"
    else
      echo "      'box revoke $user --purge' deletes them; 'box grant $user' restores access"
    fi
  fi
  if [ "$admin_member" -eq 1 ]; then
    # Not "revoked", still: what came back is the 'incus' membership grant
    # added for incus-user's socket, and their access to this host was never
    # riding on it. The project is kept. So say exactly what was taken and
    # name the two real options, instead of a summary that reads as a lockout.
    if [ "$dropped_group" -eq 1 ]; then
      echo "partial: took $user out of 'incus' — incus-user's socket key, which 'box grant' added."
      echo "         $user is NOT locked out: 'incus-admin' still opens every project on this host."
    else
      echo "no-op: $user was not in 'incus' and holds the admin tier via 'incus-admin' — nothing was taken."
    fi
    echo "       to remove their access:      gpasswd -d $user incus-admin"
    echo "       to remove the project 'box grant' provisioned for them:  box revoke $user --purge"
    exit 0
  fi
  echo "revoked: $user no longer has the restricted tier."
  exit 0
fi

# --purge: unmake what the tier made. Instances one at a time — a wildcard
# delete that half-fails leaves a state nobody can name; a loop that fails
# names the box it failed on (the wipe.sh discipline).
if has_project; then
  list="$(incus --project "$project" list --format csv --columns n)" || stopped "Incus did not list the boxes of $project"
  while IFS=, read -r inst _; do
    [ -n "$inst" ] || continue
    echo "purge: deleting instance $inst"
    incus --project "$project" delete -f "$inst" || stopped "instance $inst was not deleted"
  done <<<"$list"

  list="$(incus --project "$project" image list --format csv --columns f)" || stopped "Incus did not list the images of $project"
  while IFS=, read -r fp _; do
    [ -n "$fp" ] || continue
    incus --project "$project" image delete "$fp" || stopped "image $fp was not deleted"
  done <<<"$list"

  # A service's project holds what its tool made: profiles beyond box's own and
  # custom volumes, each of which blocks the project delete (#285). All of them
  # go — every profile but 'default' (which a project always has), and every
  # custom volume on every pool the project used.
  if [ "$service" -eq 1 ]; then
    list="$(incus --project "$project" profile list --format csv --columns n)" || stopped "Incus did not list the profiles of $project"
    while IFS=, read -r prof _; do
      if [ -z "$prof" ] || [ "$prof" = default ]; then continue; fi
      echo "purge: deleting profile $prof"
      incus --project "$project" profile delete "$prof" || stopped "profile $prof was not deleted"
    done <<<"$list"
    # Pool by pool: a pool-less 'storage volume list' is not in every 6.0.x
    # client, and a listing that errors into /dev/null deletes nothing — the
    # rehearsal's purge then died on "Only empty projects can be removed".
    pools="$(incus storage list --format csv -c n)" || stopped "Incus did not list its pools"
    for vpool in $pools; do
      list="$(incus --project "$project" storage volume list "$vpool" --format csv --columns tn)" || stopped "Incus did not list the volumes on $vpool"
      while IFS=, read -r vtype vname _; do
        [ "$vtype" = custom ] || continue
        echo "purge: deleting custom volume $vpool/$vname"
        incus --project "$project" storage volume delete "$vpool" "$vname" || stopped "volume $vpool/$vname was not deleted"
      done <<<"$list"
    done
  fi

  # Both names, for one release (#229 D7). install.sh skips host setup on an
  # upgrade, so a host upgraded to this release still carries box-net in every
  # granted project until an admin runs 'box setup-host' by hand — and in that
  # window a project holding one is NOT empty, so the delete below fails and
  # names three probes (list / image list / storage volume list) that are all
  # empty, because the blocker is a profile none of them shows. The box-net
  # line comes out with the rest of D7's compatibility, one release from now.
  incus --project "$project" profile delete box-profile >/dev/null 2>&1 || true
  incus --project "$project" profile delete box-net >/dev/null 2>&1 || true  # pre-0.10.0 name (#229)
  incus project delete "$project" \
    || stopped "could not delete $project; if something is still in it: incus --project $project list / image list / storage volume list"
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
    # The other grants' limit on this pool goes first: Incus takes no change to a
    # project that names a pool it does not know (#317).
    list="$(incus project list -f csv -c n)" || stopped "Incus did not list its projects"
    while IFS= read -r other; do
      other="${other% (current)}"
      limit="$(incus project get "$other" "limits.disk.pool.$grant_pool")" || stopped "Incus did not say the limits of $other"
      [ -z "$limit" ] || incus project unset "$other" "limits.disk.pool.$grant_pool" || stopped "the limit on $grant_pool stayed in $other"
    done <<<"$list"
    incus storage delete "$grant_pool" \
      || stopped "could not delete pool $grant_pool (incus storage show $grant_pool)"
    echo "purge: grant pool $grant_pool removed"
  else
    echo "kept: grant pool $grant_pool ('box revoke $user --purge --purge-pool' deletes it)"
  fi
fi

if incus network delete "$bridge" >/dev/null 2>&1; then
  echo "purge: private bridge $bridge removed"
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
# $SUDO test, not a bare [ -d ]: /var/lib/incus is not traversable by a
# non-root admin, so an unprivileged stat answers "absent" for a directory
# that is very much there — the same lie the absence assert below must dodge.
if $SUDO test -d "/var/lib/incus/users/$uid" 2>/dev/null; then
  # The running incus-user caches this uid's state and resets every one of
  # its connections until it restarts (measured: a re-grant right after a
  # purge failed with "connection reset by peer"). So stop the service FIRST
  # (never the socket; activation starts a fresh one on the next connection),
  # then remove the state. The cost, said out loud: every restricted user's
  # IN-FLIGHT incus-user stream drops — an open 'box shell' included; new
  # commands reconnect on their own.
  if $SUDO systemctl is-active --quiet incus-user.service 2>/dev/null; then
    echo "purge: restarting incus-user (it caches uid $uid's state) — other users' open box shell/exec sessions drop; new commands reconnect"
    $SUDO systemctl stop incus-user.service 2>/dev/null || true
  fi
  $SUDO rm -rf "/var/lib/incus/users/$uid"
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
# "not there" has to be the answer of a test that ran, and not of a failed sudo.
$SUDO test ! -d "/var/lib/incus/users/$uid" \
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
