#!/usr/bin/env bash
# uninstall-everything.sh: is a Debian 13 host the same after 'box uninstall
# --everything' as before box (#321)? For a throwaway VM: CI runs its parts as
# steps, with a reboot between them. As a user with sudo, from box's checkout.
#
#   own empty|busy      busy gives the server UFW rules and Docker of its own
#   before              notes the state; after a reboot, as UFW and Docker change it then
#   use                 installs box, makes boxes and a granted user, uninstalls it all
#   compare             fails, and prints what differs, when the state is another now
#   again               installs box once more, makes a box, and uninstalls it with --keep-incus
# shellcheck disable=SC2024  # the files are the user's, on purpose
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
d=/var/tmp/box-everything   # host-state.sh leaves /var/tmp out

install_box() {
  sudo env BOX_YES=1 BOX_INSTALL_SOURCE="$PWD" bash install.sh
  sudo test -s /etc/box/host-record
}

case "${1:-}" in
  own)
    if [ "${2:-}" = busy ]; then
      sudo apt-get update
      sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y ufw docker.io
      sudo ufw allow 22/tcp
      sudo ufw allow in on lo to any port 8080 proto tcp comment 'my own'
      sudo ufw route allow from 172.17.0.0/16
      sudo ufw --force enable
      sudo docker network create mine
    fi ;;
  before)
    # What would otherwise come along the way: the granted user, who is not box's to
    # make, directories for caches, and a unit of Debian's that turns itself off.
    sudo useradd -m -s /bin/bash tenant
    sudo mkdir -p /root/.config /root/.cache ~/.config ~/.cache
    sudo -u tenant mkdir -p /home/tenant/.config /home/tenant/.cache
    sudo systemctl start apt-listchanges.service || true
    sudo systemctl stop apt-daily.timer apt-daily-upgrade.timer
    mkdir -p "$d"
    sudo bash drill/host-state.sh > "$d/before"
    wc -l "$d/before" ;;
  use)
    install_box
    sudo box new --name one --container
    sudo box disk give one data --size 1GiB
    sudo env BOX_YES=1 box grant tenant --disk 40GiB
    sudo -i -u tenant box new --name theirs --container
    # Not box's: named, and never deleted without a yes of its own.
    sudo incus storage volume create default photos size=1GiB
    rc=0; out="$(sudo env BOX_YES=1 box uninstall --everything 2>&1)" || rc=$?
    test "$rc" -eq 3
    grep -F 'volume default/photos' <<<"$out"
    sudo box list | grep -w one
    sudo incus storage volume delete default photos
    sudo box uninstall --everything --dry-run --json > "$d/plan"
    python3 - "$d/plan" <<'PY'
import json, sys
plan = json.load(open(sys.argv[1]))
assert plan["others"] == []
have = {(e["kind"], e["name"]) for e in plan["items"]}
assert {("instance", "one"), ("instance", "theirs"), ("grant", "tenant"), ("volume", "default/data"), ("package", "incus-base")} <= have
PY
    sudo box uninstall --everything --yes ;;
  compare)
    sudo bash drill/host-state.sh > "$d/after"
    diff "$d/before" "$d/after"
    echo "the same: $(wc -l < "$d/after") lines" ;;
  again)
    install_box
    sudo box new --name one --container
    sudo box exec one -- true
    # And with Incus kept: it answers, box is gone, and no unit has failed.
    sudo box uninstall --everything --keep-incus --yes
    sudo incus list
    test ! -e /usr/bin/box
    test -z "$(systemctl list-units --failed --plain --no-legend 'box*' 'incus*')" ;;
  *) echo "usage: uninstall-everything.sh own empty|busy | before | use | compare | again" >&2; exit 2 ;;
esac
