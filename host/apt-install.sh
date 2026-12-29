#!/usr/bin/env bash
# apt-install.sh <box_….deb>: the half of install.sh that is root's. It comes unpacked
# out of that package, so its pin, its source and its record are of that version (#332).
#
# apt can take Incus 7.0 only with box's pin and Debian's backports, so both are there
# before the package that needs them. The package owns the pin from then on.
set -euo pipefail
deb="$1"
top="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"   # of the unpacked package
# shellcheck source=SCRIPTDIR/record.sh
. "$(dirname "${BASH_SOURCE[0]}")/record.sh"
export PATH="$PATH:/usr/sbin:/sbin" DEBIAN_FRONTEND=noninteractive
umask 022
# Two at once: the second waits. -o, so that nothing started in here keeps the lock.
[ -n "${BOX_LOCKED:-}" ] || BOX_LOCKED=1 exec flock -o "${BOX_RUN:-/run}/box-install.lock" bash "$0" "$@"
apt_get() { apt-get -o DPkg::Lock::Timeout=300 "$@"; }

repair_dpkg
# The host as it is, for 'box uninstall --everything' (#321). Not when box is there: what
# was before that, nobody knows any more.
if ! record_holds && [ "$(dpkg-query -W -f '${db:Status-Status}' box 2>/dev/null)" != installed ]; then
  install -d -m 755 "$(dirname "$box_record")"
  begin_record
fi

# A source of somebody else's that cannot be read is no reason to stop: the install says
# whether something is missing.
update() { apt_get update || echo "NOTE: apt could not read every package source, see above. Going on." >&2; }
pin="$box_etc/apt/preferences.d/box-incus.pref"   # dpkg keeps one that was edited, and so does this
[ -e "$pin" ] || install -D -m 644 "$top/etc/apt/preferences.d/box-incus.pref" "$pin"
[ -n "$(present incus)" ] || update   # it names a source only after its first update
# shellcheck disable=SC2016  # apt fills it in
suites="$(apt-get indextargets --format '$(RELEASE)' 'Created-By: Packages')"
if ! grep -qx trixie-backports <<<"$suites"; then   # Debian's cloud images have it
  install -m 644 "$top/usr/share/box/host/box-backports.sources" "$box_etc/apt/sources.list.d/"
  update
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
  # An apt that was cut short has not marked them as dependencies.
  recorded package | sed '/^box$/d' | xargs -r apt-mark auto >/dev/null
  { new_accounts; echo accounts-done; } | record
fi
