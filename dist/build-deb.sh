#!/usr/bin/env bash
# build-deb.sh [<directory>] [<where it is from>]: this tree as box_<VERSION>_all.deb,
# with its checksum beside it (#332). It needs dpkg-deb only. The same commit, from the
# same place, gives the same file.
#
# deb/ goes in as it is, and of the rest what stands in the cp below, whole directories:
# a new file in one of them needs nothing here.
set -euo pipefail
umask 022
tree="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
out="$(realpath "${1:-.}")"
from="${2:-local:$tree}"
v="$(cat "$tree/VERSION")"
[[ "$v" =~ ^[0-9][A-Za-z0-9.+-]*$ ]] || { echo "build-deb: VERSION is '$v', and that is no version" >&2; exit 1; }
[[ "$from" != *$'\n'* ]] || { echo "build-deb: where it is from has to be one line" >&2; exit 1; }
export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-$(git -C "$tree" log -1 --format=%ct 2>/dev/null || stat -c %Y "$tree/VERSION")}"

# '~' sorts before the end: 0.12.0-dev and 0.12.0-rc1 come before 0.12.0. The file's name
# has VERSION as it is, because GitHub turns a '~' in a name into a dot.
deb="$out/box_${v}_all.deb"
d="$(mktemp -d)"; trap 'rm -rf "$d"' EXIT
root="$d/box"; share="$root/usr/share/box"; doc="$root/usr/share/doc/box"
cp -R "$tree/deb" "$root"
mkdir -p "$share/drill" "$doc" "$root/usr/bin" "$root/usr/sbin" "$root/etc/box/firewall.d" "$root/var/lib/box"
cp -R "$tree"/{bin,guest,host,profiles,seed,VERSION} "$share/"
cp "$tree"/drill/{ask-dns,doctor,interrupt}.sh "$share/drill/"
printf '%s\n' "$from" > "$share/INSTALLED_FROM"
ln -s ../share/box/bin/box "$root/usr/bin/box"
ln -s ../share/box/host/box-firewall.sh "$root/usr/sbin/box-firewall"
cp "$tree/LICENSE" "$doc/copyright"
{ printf 'box (%s) stable; urgency=medium\n\n  * https://github.com/heavy-duty/box/releases\n\n -- ' "${v//-/\~}"
  sed -n 's/^Maintainer: //p' "$tree/deb/DEBIAN/control" | tr -d '\n'; LC_ALL=C date -ud "@$SOURCE_DATE_EPOCH" '+  %a, %d %b %Y %T +0000'
} | gzip -9n > "$doc/changelog.gz"

chmod -R u=rwX,go=rX "$root"
find "$root" -type f -exec grep -lZ '^#!' {} + | xargs -0 chmod 755
sed -i -e "s/@VERSION@/${v//-/\~}/" -e "s/@SIZE@/$(du -sk --apparent-size "$root" | cut -f1)/" "$root/DEBIAN/control"
( cd "$root"
  find etc -type f -printf '/%p\n' | sort > DEBIAN/conffiles
  find usr -type f -print0 | sort -z | xargs -0 md5sum > DEBIAN/md5sums )
dpkg-deb --root-owner-group -Zxz --threads-max=1 --build "$root" "$deb" >/dev/null
(cd "$out" && sha256sum "${deb##*/}" > "$deb.sha256")
echo "$deb"
