#!/usr/bin/env bash
# host-state.sh: print the state of this host, to compare before box's install
# and after 'box uninstall --everything' (#321). Root. It changes nothing.
#
#   sudo bash drill/host-state.sh > before
#   ...install box, use it, uninstall it...
#   sudo bash host-state.sh > after ; diff before after
#
# Copy this file out of the install tree first, as the uninstall removes that.
# Left out, because it changes on a host that nobody touches:
#   /proc /sys /dev /run /tmp /var/tmp    not on the disk, or for a moment only
#   /var/log /var/cache, /var/lib/apt     logs, downloads, package lists
#   /var/lib/docker, containerd           Docker's own, busy all the time
#   /var/lib/dpkg                         printed as the packages instead
#   /etc/passwd- and the like             copies that useradd and usermod leave
#   *.pyc, /var/lib/ucf/hashfile.N        written along the way, by Python and ucf
#   the contents of /boot/initrd.img-*    made again with each package that has a hook
#   ~/.config/incus, ~/.cache/incus       the uninstall leaves homes alone, and says so
# Under /var the names and owners are compared and not the contents. The rules of
# the firewall are printed without their counters.
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "host-state: needs root" >&2; exit 1; }
export LC_ALL=C PATH="$PATH:/usr/sbin:/sbin"

echo "== files"
skip=()
for p in /proc /sys /dev /run /tmp /var/tmp /var/log /var/cache /var/lib/apt \
         /var/lib/docker /var/lib/containerd /var/lib/dpkg; do
  skip+=(-path "$p" -prune -o)
done
left_out() { grep -vE '^[^ ]+ [^ ]+ (/etc/(passwd|group|shadow|gshadow|subuid|subgid)-|/etc/\.pwd\.lock|.*\.pyc|.*/__pycache__|/var/lib/ucf/hashfile\.[0-9]|.*/\.(config|cache)/incus(/.*)?)( |$)' || true; }
find / "${skip[@]}" -printf '%M %u:%g %p %l\n' | left_out | sort -k3
echo "== contents"
find / "${skip[@]}" -path /var -prune -o -type f ! -name 'initrd.img-*' -printf '- - %p\n' | left_out | sort | cut -c5- \
  | tr '\n' '\0' | xargs -0 -r sha256sum
echo "== packages"
# shellcheck disable=SC2016  # dpkg-query fills it in
dpkg-query -W -f '${db:Status-Abbrev} ${Package}:${Architecture} ${Version}\n' | sort
apt-mark showauto | sort | sed 's/^/auto /'
echo "== users and groups"
getent passwd; getent group
echo "== units"
systemctl list-unit-files --no-legend --no-pager | grep -v '^\(session-\|run-\)' | sort
systemctl list-units --failed --plain --no-legend --no-pager | sort
systemctl is-system-running || true
echo "== firewall"
if command -v nft >/dev/null; then nft -s list ruleset; fi
for t in iptables-save ip6tables-save; do
  if command -v "$t" >/dev/null; then "$t" 2>/dev/null | sed -E '/^#/d; s/\[[0-9]+:[0-9]+\]//'; fi
done
if command -v ufw >/dev/null; then ufw show added; fi
echo "== network"
ip -o link | awk -F': ' '{ print $2 }' | grep -v '^veth' | sort
# Not of devices that Docker makes anew at every start.
( cd /proc/sys && grep -s . net/ipv4/ip_forward fs/inotify/max_user_instances \
    net/ipv[46]/conf/*/{forwarding,accept_ra,accept_redirects,route_localnet,proxy_ndp} ) \
  | grep -v '/veth' | sort
