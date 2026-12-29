#!/usr/bin/env bash
# box's Debian package (#332): what dist/build-deb.sh puts in it, what its scripts do, and
# the release hook. Nothing is installed: dpkg-deb only reads, and the scripts run on stubs.
# How dpkg and apt take it is in CI, on a Debian 13 of its own.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0 FAIL=0

check() {
  local desc="$1" want="$2" substr="$3"; shift 3
  local out rc
  out="$("$@" 2>&1)"; rc=$?
  if [ "$rc" -ne "$want" ]; then
    echo "FAIL: $desc — exit $rc, wanted $want"
    printf '%s\n' "$out" | sed 's/^/    /'
    FAIL=$((FAIL + 1)); return
  fi
  if [ -n "$substr" ] && ! printf '%s' "$out" | grep -qF -e "$substr"; then
    echo "FAIL: $desc — output missing '$substr'"
    printf '%s\n' "$out" | sed 's/^/    /'
    FAIL=$((FAIL + 1)); return
  fi
  echo "ok: $desc"; PASS=$((PASS + 1))
}

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
export SOURCE_DATE_EPOCH=1750000000
VER="$(cat "$ROOT/VERSION")"

# --- the build ---
mkdir "$WORK/a" "$WORK/b"
check "package: builds, and prints where it is" 0 "$WORK/a/box_${VER}_all.deb" bash "$ROOT/dist/build-deb.sh" "$WORK/a" test@here
DEB="$WORK/a/box_${VER}_all.deb"
# From a tree with other file modes, under another umask and at another place.
cp -R "$ROOT"/{bin,deb,dist,guest,host,profiles,seed,drill,VERSION,LICENSE} "$WORK/b/"; chmod -R go-rwx "$WORK/b"; mkdir "$WORK/c"
( umask 077; bash "$WORK/b/dist/build-deb.sh" "$WORK/c" test@here >/dev/null )
check "package: the same tree gives the same bytes" 0 "" cmp "$DEB" "$WORK/c/box_${VER}_all.deb"
sidecar() { ( cd "$1" && sha256sum -c "box_${2}_all.deb.sha256" ); }
check "package: the checksum beside it is its own" 0 "OK" sidecar "$WORK/a" "$VER"
field() { dpkg-deb -f "$DEB" "$1"; }
check "package: a pre-release sorts before its release" 0 "" test "$(field Version)" = "${VER//-/\~}"
check "package: needs Incus 7.0, and no later series" 0 "incus (>= 7.0), incus (<< 7.1~)" field Depends
for v in 0.12.0-rc1 0.12.0; do echo "$v" > "$WORK/b/VERSION"; bash "$WORK/b/dist/build-deb.sh" "$WORK/c" >/dev/null; done
check "package: rc1 is older than the release, to dpkg" 0 "" dpkg --compare-versions \
  "$(dpkg-deb -f "$WORK/c/box_0.12.0-rc1_all.deb" Version)" lt "$(dpkg-deb -f "$WORK/c/box_0.12.0_all.deb" Version)"
for v in "" "1 0" "main"; do
  echo "$v" > "$WORK/b/VERSION"
  check "package: a VERSION that is none is refused: '$v'" 1 "that is no version" bash "$WORK/b/dist/build-deb.sh" "$WORK/c"
done

# --- what is in it ---
T="$WORK/tree"; dpkg-deb -R "$DEB" "$T"; S="$T/usr/share/box"
for d in bin guest host profiles seed; do
  check "package: has all of $d/" 0 "" diff -r "$ROOT/$d" "$S/$d"
done
echo "$VER" > "$WORK/b/VERSION"; touch "$WORK/b/host/new.sh"; bash "$WORK/b/dist/build-deb.sh" "$WORK/c" >/dev/null
check "package: ...a new file in host/ too, with no list to keep" 0 "usr/share/box/host/new.sh" dpkg-deb -c "$WORK/c/box_${VER}_all.deb"
check "package: says where it is from" 0 "test@here" cat "$S/INSTALLED_FROM"
for l in "usr/bin/box ../share/box/bin/box" "usr/sbin/box-firewall ../share/box/host/box-firewall.sh"; do
  check "package: /${l% *} leads to its script" 0 "" test "$(readlink "$T/${l% *}")" = "${l#* }" -a -x "$T/${l% *}"
done
check "package: box answers from it" 0 "box $VER (" "$S/bin/box" --version
# doctor.sh reads others by its own directory: one that is not in the package ends it.
sources_there() { local f n bad=""; for f in "$S"/bin/box "$S"/*/*.sh; do
    while read -r n; do [ -e "$(dirname "$f")/$n" ] || [ -e "$S/host/$n" ] || bad+=" $f:$n"; done \
      < <(sed -nE 's|^ *\. .*/([a-z-]+\.sh)"$|\1|p' "$f"); done; [ -z "$bad" ] || { echo "missing:$bad"; return 1; }; }
check "package: every script that another one reads is in it" 0 "" sources_there
check "package: everything under /etc is a conffile, and so an admin's change is kept" 0 "" \
  diff <(cd "$T" && find etc -type f -printf '/%p\n' | sort) "$T/DEBIAN/conffiles"
# shellcheck disable=SC2016  # expands in the child shell
# shellcheck disable=SC2016  # expand in the child shells
check "package: what its units start is in it, and executable" 0 "" bash -c 'for f in $(sed -n "s/^Exec[A-Za-z]*=-*\(\/usr\/[a-z/.-]*box[a-z/.-]*\).*/\1/p" "$1"/usr/lib/systemd/system/*.service); do test -x "$1$f" || { echo "$f"; exit 1; }; done' _ "$T"
check "package: nothing in it names a place of before the package" 1 "" grep -rnE '/usr/local/s?bin/box-|/opt/box/' "$S/bin" "$S/host" "$S/guest" "$S/drill" "$T/usr/lib" 
# shellcheck disable=SC2016
check "package: every other file has its checksum, for dpkg --verify" 0 "" bash -c 'cd "$1" && md5sum --quiet -c DEBIAN/md5sums && [ "$(wc -l < DEBIAN/md5sums)" = "$(find usr -type f | wc -l)" ]' _ "$T"
# shellcheck disable=SC2016
check "package: what runs is executable, and all can read it" 1 "" bash -c 'find "$1" ! -type l ! -perm -o=r | grep .; grep -rlE "^#!" "$1" | xargs stat -c "%a %n" | grep -v ^755' _ "$T"

# --- what box tells its user to run or read is there (#351) ---
verbs="$("$S/bin/box" help | sed -n '/^COMMANDS/,/^OPTIONS/s/^  \([a-z-]*\) .*/\1/p')"
# And what the scripts print, without their comments and calls.
# shellcheck disable=SC2016  # not to be expanded
{ for c in help $verbs; do "$S/bin/box" help "$c"; done
  find "$S"/{bin,host,guest,drill} "$T"/DEBIAN/{pre,post}* -type f -exec sed -E 's/^[[:space:]]*#.*//; s/  # .*//; /^cmd_[a-z_]*\(\) *\{ host_script/d; /gpu\.sh (\$1|list\|)/d' {} +
} > "$WORK/said"
absent() {   # absent <text>...: the commands and files of box in it that a host with box does not have
  local x; while read -r x; do grep -qxF "$x" <<<"$verbs" || echo "box $x"; done \
    < <(grep -ohE "(['\`]|sudo |[a-z]:  |&& )box [a-z][a-z-]*" "$@" | sed 's/.*box //' | sort -u)
  while read -r x; do [ -e "$T$x" ] || [ -L "$T$x" ] || echo "$x"; done \
    < <(grep -ohE '/usr/(share|s?bin|lib)/[a-z/.-]*box[A-Za-z0-9/.-]*[A-Za-z0-9]' "$@" | sort -u)
}
check "said: commands were found, so this looks at something" 0 "" grep -q "box setup-host" "$WORK/said"
check "said: every command and file of box in its help and messages is there" 0 "" test -z "$(absent "$WORK/said")"
# A line of a code block that begins with box is a command too (#357).
awk '/^```/ { code = !code } { print (code && /^box / ? "\047" : "") $0 }' "$ROOT/README.md" > "$WORK/readme"
check "said: ...and in the README" 0 "" test -z "$(absent "$WORK/readme")"
bare='(^|[^]/A-Za-z0-9_.$*-])([a-z-]+/)?[a-z][a-z-]*\.(sh|env)\b'
check "said: no script by a name that only a checkout has" 1 "" grep -nE "$bare" "$WORK/said"

# --- its scripts ---
B="$WORK/bin"; mkdir "$B"
for c in deb-systemd-helper deb-systemd-invoke systemctl nft setfacl; do
  # shellcheck disable=SC2016  # expands in the stub
  printf '#!/bin/sh\necho "%s $*" >> "$LOG"\ncase "$*" in *was-enabled*) [ -z "${DISABLED:-}" ] ;; *) [ -z "${FAILS:-}" ] ;; esac\n' "$c" > "$B/$c"
done
chmod +x "$B"/*
export LOG="$WORK/log"
# The paths of the host are those of a directory here.
P="$WORK/scripts"; H="$WORK/h"; mkdir "$P"
for f in preinst postinst prerm postrm; do
  check "$f: is valid sh" 0 "" sh -n "$ROOT/deb/DEBIAN/$f"
  sed -E "s#/(usr/local|opt|etc|run|var)/#$H/\1/#g; s#getent passwd#cat $H/passwd#" "$ROOT/deb/DEBIAN/$f" > "$P/$f"
done
host() { rm -rf "$H" "$LOG"; mkdir -p "$H/run/systemd/system" "$H/var/lib/box" "$H/var/lib/systemd/timers" "$H/etc/box/firewall.d" "$H/etc/box/shares" "$H/etc/apt/sources.list.d" "$H/home/ann"
  echo "ann:x:1000:1000::$H/home/ann:/bin/bash" > "$H/passwd"; : > "$LOG"; }
script() { local f="$1"; shift; env PATH="$B:$PATH" sh "$P/$f" "$@"; }

host; check "preinst: a fresh host is fine" 0 "" script preinst install
for old in usr/local/bin/box opt/box etc/systemd/system/box-firewall.service home/ann/.local/share/box/versions; do
  host; mkdir -p "$H/$old"
  check "preinst: refuses an install from before the package: $old" 1 "nothing was changed" script preinst install
  check "preinst: ...by name, with what to do: $old" 1 "$H/${old%/versions}" script preinst install
  check "preinst: ...but says nothing in an upgrade: $old" 0 "" script preinst upgrade 0.12.0
  check "preinst: ...nor over box's package that was removed, as the file is the owner's then (#332): $old" 0 "" script preinst install 0.12.0
done
host; mkdir -p "$H/usr/local/bin"; ln -s /nowhere "$H/usr/local/bin/box"
check "preinst: ...also a link that leads nowhere" 1 "box uninstall --all --purge-host" script preinst install

host; check "postinst: turns the units on, and loads this version's rules" 0 "" script postinst configure
check "postinst: ...with a list of who may open incus-user's socket, and nobody in it (#354)" 0 "0" stat -c %s "$H/etc/box/users.acl"
mkdir -p "$H/var/lib/incus"; : > "$H/var/lib/incus/unix.socket.user"; echo u:1500:rw > "$H/etc/box/users.acl"; script postinst configure 0.12.0
check "postinst: ...which an upgrade keeps, and sets without a restart (#354)" 0 "setfacl -b -m g::- -M $H/etc/box/users.acl $H/var/lib/incus/unix.socket.user" grep setfacl "$LOG"
check "postinst: ...as it was (#354)" 0 "u:1500:rw" cat "$H/etc/box/users.acl"
host; script postinst configure
check "postinst: ...a card in use is not touched" 1 "" grep 'invoke.*box-gpu' "$LOG"
check "postinst: ...these" 0 "" grep -qx 'deb-systemd-invoke restart box-firewall.service box-incus-update.timer' "$LOG"
check "postinst: ...enabled, with the one for cards" 0 "3" grep -c '^deb-systemd-helper enable ' "$LOG"
host; DISABLED=1 script postinst configure 0.11.0
check "postinst: a unit that somebody disabled stays so ('box updates off')" 1 "" grep '^deb-systemd-helper enable' "$LOG"
host; check "postinst: rules that do not load leave no half installed package" 0 "" env FAILS=1 PATH="$B:$PATH" sh "$P/postinst" configure

host; touch "$H/var/lib/box/stack"
check "prerm: does not go from a host that is set up for boxes" 1 "box teardown-host" script prerm remove
check "prerm: ...before it stops anything" 0 "" test ! -s "$LOG"
check "prerm: ...but is no hindrance to an upgrade" 0 "" script prerm upgrade 0.12.1
check "prerm: ...which leaves the rules loaded" 0 "" test ! -s "$LOG"
rm "$H/var/lib/box/stack"
check "prerm: goes from one that is not" 0 "" script prerm remove
check "prerm: ...and stops its units" 0 "" grep -qx 'deb-systemd-invoke stop box-incus-update.timer box-firewall.service' "$LOG"

host; check "postrm: takes the rules along" 0 "" script postrm remove
check "postrm: ...after systemd has forgotten its drop-ins, and failures of its units (#327, #332)" 0 "systemctl daemon-reload,systemctl reset-failed box-firewall.service,systemctl reset-failed box-gpu.service,systemctl reset-failed box-incus-update.service,systemctl reset-failed box-incus-update.timer,systemctl try-restart incus-user.socket,nft delete table inet box,nft delete table bridge box" paste -sd, "$LOG"
touch "$H/etc/box/host-record" "$H/etc/box/disk.lock" "$H/etc/box/gpu.lock" "$H/etc/box/users.acl" "$H/var/lib/box/incus-update" "$H/etc/apt/sources.list.d/box-backports.sources" "$H/var/lib/systemd/timers/stamp-box-incus-update.timer"
check "postrm: a purge" 0 "" script postrm purge
left() { ( cd "$H" && find etc var -type f -o -type d -name '*box*' ); }
check "postrm: ...leaves nothing of box" 0 "" test -z "$(left)"
host; echo 'tcp 9' > "$H/etc/box/firewall.d/gig.conf"; script postrm purge
check "postrm: ...but the port file of another tool" 0 "etc/box/firewall.d/gig.conf" left
for a in upgrade failed-upgrade abort-install; do host; script postrm $a 0.12.1
  check "postrm: does nothing in '$a'" 0 "" test ! -s "$LOG"; done

# --- the release hook ---
ACTION="$ROOT/.github/actions/release-artifact/action.yml"
check "release hook: has exactly one step" 0 "1" grep -c '^    - ' "$ACTION"
awk '/^      run: \|$/ { p = 1; next } p { sub(/^        /, ""); print }' "$ACTION" > "$WORK/hook"
G="$WORK/repo"; mkdir "$G"; cp -R "$ROOT"/{bin,deb,dist,guest,host,profiles,seed,drill,VERSION,LICENSE} "$G/"; echo 1.2.3 > "$G/VERSION"
git -C "$G" init -q -b main; git -C "$G" add -A; git -C "$G" -c user.name=t -c user.email=t@example.com commit -qm release
echo "state of the job" > "$G/host/not-committed"
hook() { env -u SOURCE_DATE_EPOCH GITHUB_WORKSPACE="$G" GITHUB_REPOSITORY=heavy-duty/box RELEASE_ASSETS_DIR="$WORK/assets" VERSION="$1" bash "$WORK/hook"; }
check "release hook: builds" 0 "box_1.2.3_all.deb" hook 1.2.3
# shellcheck disable=SC2016
check "release hook: ...the package and its checksum, and nothing else" 0 "box_1.2.3_all.deb box_1.2.3_all.deb.sha256" bash -c 'ls "$1" | xargs' _ "$WORK/assets"
check "release hook: ...which fit" 0 "OK" sidecar "$WORK/assets" 1.2.3
dpkg-deb -x "$WORK/assets/box_1.2.3_all.deb" "$WORK/rel"
check "release hook: ...from the release" 0 "heavy-duty/box@1.2.3" cat "$WORK/rel/usr/share/box/INSTALLED_FROM"
check "release hook: ...and from the commit, not from what lies around" 1 "" test -e "$WORK/rel/usr/share/box/host/not-committed"
check "release hook: a VERSION that is not the release's ends it" 1 "" hook 1.2.4

echo "---"
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
