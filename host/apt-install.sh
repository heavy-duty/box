#!/usr/bin/env bash
# apt-install.sh <box_….deb>: the half of install.sh that is root's. It comes unpacked
# out of that package, so its pin, its source and its record are of that version (#332).
#
# apt can take Incus 7.0 only with box's pin and Debian's backports, so both are there
# before the package that needs them. The package owns the pin from then on.
#
# The work is done by a copy of it in a unit of systemd, as 'box updates now' is, so that
# a lost connection does not cut dpkg off halfway. It exits as apt did.
set -euo pipefail
deb="$1"
top="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"   # of the unpacked package
# shellcheck source=SCRIPTDIR/record.sh
. "$(dirname "${BASH_SOURCE[0]}")/record.sh"
export PATH="$PATH:/usr/sbin:/sbin" DEBIAN_FRONTEND=noninteractive
umask 022
if [ "${2:-}" != --work ]; then
  no_uninstall
  run="$(mktemp -d "${BOX_RUN:-/run}/box-install.XXXXXX")"; chmod 755 "$run"   # apt reads the package as another user
  cp -R "$top" "$run/tree"; cp "$deb" "$run/box.deb"; : > "$run/log"
  exec 7<"$run/log"   # the unit takes the directory along when it ends
  trap 'echo; echo "box-install: apt goes on without you. The same command again waits for it, and goes on from there." >&2; exit 130' INT
  env=(); for v in http_proxy https_proxy no_proxy; do [ -z "${!v:-}" ] || env+=("--setenv=$v"); done
  # A shutdown waits for the install: only the outer shell gets the signal, and it goes on.
  # shellcheck disable=SC2016  # expands in the unit
  systemd-run --quiet --wait --collect --unit="${run##*/}" --description="install box" ${env[@]+"${env[@]}"} \
    -p KillMode=process -p TimeoutStopSec=900 -p "StandardOutput=append:$run/log" -p "StandardError=append:$run/log" \
    bash -c 'trap "rm -rf \"\$0\"" EXIT; trap : TERM; bash "$0/tree/usr/share/box/host/apt-install.sh" "$0/box.deb" --work' "$run" &
  tail -n +1 -f --pid="$!" <&7
  rc=0; wait "$!" || rc=$?
  cat <&7   # what tail left: not every tail looks once more when the unit has ended
  rm -rf "$run"   # where the unit did not start
  exit "$rc"
fi
# Two at once: the second waits. -o, so that nothing started in here keeps the lock.
if [ -z "${BOX_LOCKED:-}" ]; then
  flock -n "${BOX_RUN:-/run}/box-install.lock" true || echo "Another install is at work. This waits for it."
  BOX_LOCKED=1 exec flock -o "${BOX_RUN:-/run}/box-install.lock" bash "$0" "$@"
fi
apt_get() { apt-get -o DPkg::Lock::Timeout=300 "$@"; }

# What a power cut has emptied is written again, before apt is asked for anything (#362).
# dpkg keeps a pin that was edited, and so does this.
pin="$box_etc/apt/preferences.d/box-incus.pref"; source="$box_etc/apt/sources.list.d/box-backports.sources"
place() { [ -s "$2" ] || { install -d -m 755 "$(dirname "$2")"; settle "$2" < "$1"; }; }
place_pin() { place "$top/etc/apt/preferences.d/box-incus.pref" "$pin"; }
place_source() { place "$top/usr/share/box/host/box-backports.sources" "$source"; }
[ ! -e "$pin" ] || place_pin
[ ! -e "$source" ] || place_source

repair_dpkg || { echo "box-install: what was cut off could not be finished, and the reason stands above. By hand: $by_hand_dpkg" >&2; exit 1; }
# The host as it is, for 'box uninstall --everything' (#321). Not when box is there: what
# was before that, nobody knows any more.
if ! record_holds && [ "$(dpkg-query -W -f '${db:Status-Status}' box 2>/dev/null)" != installed ]; then
  install -d -m 755 "$(dirname "$box_record")"
  begin_record
fi

# A source of somebody else's that cannot be read is no reason to stop: the install says
# whether something is missing.
update() { apt_get update || echo "NOTE: apt could not read every package source, see above. Going on." >&2; }
place_pin
if mend_lists || [ -z "$(present incus)" ]; then update; fi   # it names a source only after its first update
# shellcheck disable=SC2016  # apt fills it in
suites="$(apt-get indextargets --format '$(RELEASE)' 'Created-By: Packages')"
if ! grep -qx trixie-backports <<<"$suites"; then   # Debian's cloud images have it
  place_source
  update
fi
# apt marks what comes as a dependency, all in one go before dpkg runs. Where not one of
# them is marked, a power cut took that. Else a missing mark is somebody's wish.
auto="$(apt-mark showauto)"   # no pipe: a grep that ends early kills apt-mark, and that reads as "none" (#357)
if [ -e "$box_record" ] && ! grep -qxF -f <(recorded package) <<<"$auto"; then
  # shellcheck disable=SC2046  # package names
  present $(recorded package | sed '/^box$/d') | xargs -r apt-mark auto >/dev/null
fi
# A package that is there and only upgraded shows its old version in brackets.
will="$(apt_get -s install "$deb")"
awk '$1 == "Inst" && $3 !~ /^\[/ { print "package " $2 }' <<<"$will" | record
# The mark comes when apt has the lock and all downloads, right before dpkg (record_holds).
# After the hooks of this host, as one of them may still stop apt. apt tells it the packages.
apt_get install -y --no-remove --reinstall --allow-downgrades \
  -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
  -o "DPkg::Pre-Install-Pkgs::=cat >/dev/null; if [ -e '$box_record' ]; then grep -qx apt-began '$box_record' || echo apt-began >> '$box_record'; sync '$box_record'; fi" "$deb"

if [ -e "$box_record" ] && ! grep -qx accounts-done "$box_record"; then
  # shellcheck disable=SC2046  # package names
  { package_accounts $(recorded package) | sed 's/^/made-/'; echo accounts-done; } | record
fi
