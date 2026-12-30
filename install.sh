#!/usr/bin/env bash
# box installer: curl -fsSL https://raw.githubusercontent.com/heavy-duty/box/main/install.sh | bash
#
# Installs box's Debian package for the whole host, and then sets the host up (#332).
# The same again repairs or upgrades; with BOX_REF it also goes back to an older version.
#
#   BOX_REF=<tag>           that release, and not the latest one
#   BOX_REF=<branch|commit> is built into a package here, for development
#   BOX_INSTALL_SOURCE=<box_….deb | checkout>   no download of box
#   BOX_INSTALLED_FROM=<line>   what a package that is built here says it is from
#   BOX_REPO=<owner/repo>   a fork
#   BOX_YES=1               asks nothing
#   BOX_SKIP_SETUP_HOST=1   stops after the package
#   BOX_STORAGE_SIZE, BOX_STORAGE_SOURCE, BOX_SUBNET, BOX_DNS   for 'box setup-host', see there
#
# Exits 1 when box was not installed, and 3 when it was and the host setup failed (#313).
set -euo pipefail

log() { printf 'box-install: %s\n' "$*"; }
die() { printf 'box-install: ERROR: %s\n' "$*" >&2; exit 1; }

# Under 'curl | bash' this script is stdin, so questions go to the terminal.
confirm() {
  local reply=""
  [ -z "${BOX_YES:-}" ] || return 0
  { true >/dev/tty; } 2>/dev/null || die "no terminal to ask on. BOX_YES=1 means yes to all."
  printf 'box-install: %s [y/N] ' "$1" >/dev/tty
  read -r reply </dev/tty || true
  case "$reply" in y|Y|yes|YES) ;; *) return 1 ;; esac
}

# A server that does not answer, or stops sending, is a failure and not a wait for ever.
fetch() { curl -fsSL --connect-timeout 30 --speed-limit 1 --speed-time 60 "$@"; }

# Puts box's package at $work/box.deb, from wherever it was asked for. The checksum comes
# first and is checked before anything reads the package.
get_package() {
  local base name src="${BOX_INSTALL_SOURCE:-}" from rc=0
  if [ -f "$src" ]; then
    [ ! -f "$src.sha256" ] || (cd "$(dirname "$src")" && sha256sum --quiet -c "$(basename "$src").sha256") ||
      die "$src is not what the checksum beside it says"
    cp "$src" "$work/box.deb"
    return
  elif [ -n "$src" ]; then
    [ -x "$src/dist/build-deb.sh" ] || die "BOX_INSTALL_SOURCE is no package and no checkout of box: $src"
    from="${BOX_INSTALLED_FROM:-local:$src}"
  else
    if [ -z "$ref" ]; then   # GitHub answers with a redirect to the tag (#83)
      base="$(curl -fsSI --connect-timeout 30 --max-time 60 -o /dev/null -w '%{redirect_url}' "https://github.com/$repo/releases/latest")" || true
      case "$base" in */releases/tag/?*) ref="${base##*/}" ;; *) die "cannot see which release of $repo is the latest. BOX_REF=<tag> names one." ;; esac
    fi
    name="box_${ref}_all.deb"; base="https://github.com/$repo/releases/download/$ref"
    fetch "$base/$name.sha256" -o "$work/$name.sha256" 2>/dev/null || rc=$?
    if [ "$rc" -eq 0 ]; then
      log "downloading $name"
      fetch "$base/$name" -o "$work/$name" || die "failed to download $base/$name"
      (cd "$work" && sha256sum --quiet -c "$name.sha256") || die "$name is not what its checksum says. Nothing was installed."
      mv "$work/$name" "$work/box.deb"
      return
    fi
    # 22 is "not found".
    [ "$rc" -ne 22 ] || [ -n "${BOX_REF:-}" ] ||
      die "the latest release of $repo, $ref, has no package: it is from before box was one. BOX_REF=main installs what is to be the next. Nothing was changed."
    [ "$rc" -eq 22 ] || die "failed to download $base/$name.sha256 (curl $rc)"
    log "$repo has no release '$ref' with a package: building it from the source"
    mkdir "$work/src"
    fetch "https://github.com/$repo/archive/$ref.tar.gz" -o "$work/src.tar.gz" || die "'$ref' is no release, branch or commit of $repo"
    tar -xzf "$work/src.tar.gz" -C "$work/src" --strip-components=1 || die "the source of '$ref' did not come whole. Run this again. Nothing was changed."
    src="$work/src"; from="$repo@$ref"
    [ -x "$src/dist/build-deb.sh" ] || die "'$ref' is from before box was a package. Use the install.sh of that version."
  fi
  mkdir "$work/out"
  bash "$src/dist/build-deb.sh" "$work/out" "$from" >/dev/null || die "box's package could not be built from $src, and the reason stands above. Nothing was changed."
  mv "$work"/out/*.deb "$work/box.deb"
}

main() {
  local repo="${BOX_REPO:-heavy-duty/box}" ref="${BOX_REF:-}" work have sudo=()
  if [ "$(id -u)" -ne 0 ]; then
    command -v sudo >/dev/null || die "this needs root, and there is no sudo"
    sudo=(sudo -H "--preserve-env=http_proxy,https_proxy,no_proxy")   # for apt
  fi

  # What could go wrong is asked before anything is changed.
  # shellcheck disable=SC1090
  have="$(. "${BOX_OS_RELEASE:-/etc/os-release}" && echo "${ID:-} ${VERSION_ID:-}")" || true   # settable for the tests
  [ "$have" = "debian 13" ] || die "box runs on Debian 13 hosts only, and this one says '$have'. Nothing was changed."
  [ -z "${BOX_HOME:-}${BOX_BIN:-}" ] || die "box is a Debian package now, for the whole host: BOX_HOME and BOX_BIN are gone. Nothing was changed."
  [ -n "${BOX_INSTALL_SOURCE:-}" ] || command -v curl >/dev/null || die "curl is missing: sudo apt install curl"
  confirm "Install box from ${BOX_INSTALL_SOURCE:-$repo@${ref:-latest release}}, with Incus, for the whole host?" ||
    die "cancelled, nothing was changed."

  work="$(mktemp -d)"; chmod 755 "$work"   # apt reads the package as another user
  # shellcheck disable=SC2064
  trap "rm -rf '$work'" EXIT
  trap 'exit 130' INT
  get_package
  dpkg-deb -R "$work/box.deb" "$work/tree" || die "that is no whole package of box: the file is cut short, or another one. Get it again. Nothing was changed."
  # An install from before 0.12.0, and then its Incus, which is of another series too. As
  # dpkg calls it: with the version of box's package that is here, and as root, which alone
  # can look into every home (#355).
  have="$(dpkg-query -W -f '${Version}' box 2>/dev/null)" || true
  "${sudo[@]}" sh "$work/tree/DEBIAN/preinst" install ${have:+"$have"} </dev/null ||
    die "box cannot be installed here: the reason stands above. Nothing was changed."
  # Whatever state a package is in: an install that was cut short can be gone on with, and
  # one that was removed and not purged has left its data.
  have="$(dpkg-query -W -f '${Package} ${db:Status-Status} ${Version}\n' incus-base incus incus-client 2>/dev/null)" || true
  if [ -z "$have" ] && command -v incus >/dev/null; then
    die "this host's Incus is not Debian's package. box installs that one itself, on a fresh Debian 13. Nothing was changed."
  fi
  have="$(awk 'NF && $2 != "not-installed" && $3 !~ /^7\.0\./ { print $1, $3; exit }' <<<"$have")"
  [ -z "$have" ] || die "this host has $have, and box needs Debian's Incus 7.0. box does not migrate a host: keep what you need, and start with a fresh Debian 13. Where you need nothing of it: sudo apt purge 'incus*'. Nothing was changed."
  # No input, here and below: a child that reads it would eat the rest of this script.
  "${sudo[@]}" bash "$work/tree/usr/share/box/host/apt-install.sh" "$work/box.deb" </dev/null ||
    die "apt did not install the package, and says why above. When that is mended, run this again."

  if [ -n "${BOX_SKIP_SETUP_HOST:-}" ] || ! confirm "Set this host up for boxes now: storage pool, network, profile?"; then
    log "installed: $(box --version). Before the first box: box setup-host"
  elif box setup-host </dev/null; then
    have="Try:"
    if [ "$(id -u)" -ne 0 ] && [[ " $(id -nG) " != *" incus-admin "* ]]; then have="First log out and in again: you are in the group incus-admin only from the next login on. Then:"; fi
    log "installed: $(box --version). $have box new --name test"
  else
    log "box is installed, and the host is not set up. Fix the error above, then run: box setup-host" >&2
    exit 3
  fi
}
main
