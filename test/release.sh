#!/usr/bin/env bash
# install.sh and the root half of it, host/apt-install.sh (#332): from where they take
# box's package, and what they do to a host. Shared release machinery lives in
# heavy-duty/ceremony and is tested there.
#
# Everything that could change this machine is a stub: apt-get, apt-mark, dpkg,
# dpkg-query, sudo, curl and box, and /etc is a directory here.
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
export WORK
B="$WORK/bin"; mkdir -p "$B" "$WORK/web" "$WORK/tmp" "$WORK/run"
ln -s /usr/bin/* "$B/"   # but nothing of what follows is the real one
rm -f "$B"/{apt,apt-get,apt-mark,dpkg,dpkg-query,systemctl,systemd-run,sudo,curl,box,incus,id,getent}

cat > "$B/curl" <<'SHIM'
#!/usr/bin/env bash
# The web is a directory: https://<x> is $WORK/web/<x>. /releases/latest is a redirect.
out=""; for a; do [ "${prev:-}" != -o ] || out="$a"; case "$a" in https://*) url="$a" ;; esac; prev="$a"; done
echo "$url" >> "$WORK/urls"; echo "$*" >> "$WORK/curls"
[ -z "${CURL_RC:-}" ] || exit "$CURL_RC"
case "$url" in */releases/latest) printf '%s' "${LATEST:-}"; exit ;; esac
[ -e "$WORK/web/${url#https://}" ] || exit 22
cp "$WORK/web/${url#https://}" "$out"
SHIM
cat > "$B/stub" <<'SHIM'
#!/usr/bin/env bash
# dpkg's state is a file here: "<package> <status> <version>".
me="${0##*/}"; e="$WORK/etc"; db="$WORK/dpkg"
case "$me $*" in dpkg-query*|getent*|systemctl*|*showauto) ;; *) echo "$me $*" >> "$WORK/log" ;; esac
case "$me $*" in
  "sudo -H "*) [ -z "${NOSUDO:-}" ] || exit 1; shift; keep=,   # it keeps of the environment what it is told to
    case "$1" in --preserve-env=*) keep=",${1#*=},"; shift ;; esac
    for v in http_proxy https_proxy no_proxy; do case "$keep" in *",$v,"*) ;; *) unset "$v" ;; esac; done; exec "$@" ;;
  "dpkg-query -W -f "*Eflag*) [ -z "${HALF:-}" ] || printf '%s\n' "ok libc6" "reinstreq $HALF" ;;
  "dpkg-query -W -f "*) f="$3"; shift 3; rc=0
    [ "$#" -gt 0 ] || while read -r p _; do set -- "$@" "$p"; done < "$db"
    for p; do read -r _ st v < <(grep "^$p " "$db") || { rc=1; continue; }
      o="${f//\$\{Package\}/$p}"; o="${o//\$\{db:Status-Status\}/$st}"; printf '%b' "${o//\$\{Version\}/$v}"; done; exit "$rc" ;;
  "systemctl is-active --quiet box-uninstall") [ -n "${UNINSTALLS:-}" ] ;;
  systemd-run*) while [ "$1" != bash ]; do case "$1" in StandardOutput=append:*) out="${1#*append:}" ;; esac; shift; done
    [ -z "${HANGS_UP:-}" ] || kill $(ps -o ppid= "$PPID") "$PPID"   # both halves of the caller
    setsid "$@" >> "$out" 2>&1 ;;
  "apt-mark showauto") [ ! -e "$WORK/auto" ] || cat "$WORK/auto" ;;
  "getent passwd") echo root:x:0:0::/root:/bin/sh ;;
  "dpkg --audit") [ -e "$WORK/mended" ] || printf '%s' "${AUDIT:-}" ;;
  # As the real one, where a package stopped at a changed file and nobody can answer.
  "dpkg "*"--configure -a") [ -z "${CONFFILE:-}" ] || [[ " $* " = *" --force-confdef --force-confold "* ]] || { echo "end of file on stdin at conffile prompt" >&2; exit 1; }
    [ -z "${CONFIGURE_RC:-}" ] || exit 1
    [ -z "${HALF:-}" ] || { echo "package is in a very bad inconsistent state" >&2; exit 1; }
    [ -n "${LISTS_BAD:-}" ] || : > "$WORK/mended" ;;
  "apt-get "*" install --fix-broken "*) ls "$WORK/var/lib/apt/lists" > "$WORK/lists-then" 2>/dev/null; exit "${FIX_RC:-0}" ;;
  "apt-get "*" check") [ -z "${LOCKED:-}" ] || { echo "E: Unable to acquire the dpkg frontend lock (/var/lib/dpkg/lock-frontend), is another process using it?" >&2; exit 100; }
    [ -e "$WORK/mended" ] || exit "${CHECK_RC:-0}" ;;
  "apt-get "*" update") for a; do case "$a" in APT::Update::Pre-Invoke::=*) sh -c "${a#*=}" ;; esac; done; exit "${UPDATE_RC:-0}" ;;
  "apt-get indextargets "*) printf '%s\n' trixie ${SUITES:-} ;;
  "apt-get -s autoremove") echo 'Remv dusty [1]' ;;
  "apt-get "*" -s install "*) [ -z "${ONLY_BOX:-}" ] || { echo 'Inst box (1 local)'; exit; }
    printf 'Inst lxcfs (6 Debian:13 [amd64])\nInst libold [1.0] (1.1 Debian:13 [amd64])\nInst incus-base (7 Debian:13 [amd64]) []\nInst incus (7 Debian:13 [amd64]) []\nInst box (1 local)\nConf incus (7 x)\n' ;;
  "apt-get "*" install -y "*)
    cp "$BOX_HOST_RECORD" "$WORK/at-install" 2>/dev/null; cp "${@: -1}" "$WORK/installed.deb"
    [ -z "${SAYS:-}" ] || echo "$SAYS"
    [ -z "${APT_FAILS:-}" ] || exit 100   # a lock, or a download: dpkg never runs
    for a; do case "$a" in DPkg::Pre-Install-Pkgs::=*) echo box | sh -c "${a#*=}" || exit 100 ;; esac; done
    # What a power cut leaves: the first of them, and nothing of the rest.
    for p in lxcfs incus-base incus box; do
      grep -q "^$p " "$db" || echo "$p installed 7.0.2" >> "$db"; [ -z "${APT_CUT:-}" ] || exit 100; done
    echo 'incus:x:987:' >> "$e/group"; echo 1 > "$WORK/sys/net/ipv4/ip_forward" ;;
  "box setup-host") echo "size ${BOX_STORAGE_SIZE:-none}" >> "$WORK/log"; exit "${SETUP_RC:-0}" ;;
  "box --version") echo "box 9 (/usr/share/box)" ;;
esac
SHIM
# shellcheck disable=SC2016
printf '#!/bin/sh\n[ "$1" != -nG ] || { echo "${FAKE_GROUPS:-users incus-admin}"; exit; }\necho "${FAKE_UID:-1000}"\n' > "$B/id"
chmod +x "$B"/{curl,stub,id}; for c in apt-get apt-mark dpkg dpkg-query systemctl systemd-run sudo box getent; do ln -s stub "$B/$c"; done
printf 'ID=debian\nVERSION_ID="13"\n' > "$WORK/debian13"

# A box to install. Its preinst asks for a directory here, and not for this machine's.
SRC="$WORK/src"; mkdir "$SRC"; cp -R "$ROOT"/{bin,deb,dist,guest,host,profiles,seed,drill,VERSION,LICENSE} "$SRC/"
sed -i "s# /usr/local/bin/box /opt/box /etc/systemd/system/box-firewall.service;# $WORK/old;#" "$SRC/deb/DEBIAN/preinst"
WEB="$WORK/web/github.com/heavy-duty/box"
release() { echo "$1" > "$SRC/VERSION"; mkdir -p "$WEB/releases/download/$1"; bash "$SRC/dist/build-deb.sh" "$WEB/releases/download/$1" "heavy-duty/box@$1" >/dev/null; }
release 9.9.9; release 9.9.10-rc1
echo 9.9.11-dev > "$SRC/VERSION"; mkdir -p "$WEB/archive"; tar -C "$WORK" --transform 's/^src/box-main/' -czf "$WEB/archive/main.tar.gz" src
mkdir "$WORK/older"; cp "$ROOT/README.md" "$WORK/older/"; tar -C "$WORK" -czf "$WEB/archive/0.11.0.tar.gz" older

# inst [VAR=val ...]: install.sh on a fresh host, as a user with sudo.
fresh() { rm -rf "${WORK:?}"/{etc,sys,log,urls,at-install,installed.deb,record,var,auto,mended}; mkdir -p "$WORK/etc/apt/sources.list.d" "$WORK/sys/net/ipv4"
  echo 0 > "$WORK/sys/net/ipv4/ip_forward"; echo root:x:0: > "$WORK/etc/group"; echo root:x:0:0:: > "$WORK/etc/passwd"
  mkdir -p "$WORK/var/lib/dpkg/info"; echo 'systemd-sysusers incus.conf' > "$WORK/var/lib/dpkg/info/incus-base.postinst"
  echo 'libold installed 1.0' > "$WORK/dpkg"; : > "$WORK/etc/subuid"; : > "$WORK/etc/subgid"; }
again() { rm -f "$WORK/log" "$WORK/urls"; env -u BOX_REF -u BOX_REPO -u BOX_HOME -u BOX_BIN PATH="$B" TMPDIR="$WORK/tmp" BOX_OS_RELEASE="$WORK/debian13" BOX_ETC="$WORK/etc" BOX_VAR="$WORK/var" BOX_RUN="$WORK/run" \
  BOX_HOST_RECORD="$WORK/record/host-record" BOX_PROC_SYS="$WORK/sys" LATEST="https://github.com/heavy-duty/box/releases/tag/9.9.9" BOX_YES=1 "$@" bash "$ROOT/install.sh" </dev/null; }
inst() { fresh; again "$@"; }
from() { dpkg-deb --fsys-tarfile "$WORK/installed.deb" | tar -xO ./usr/share/box/INSTALLED_FROM; }
nothing() { [ ! -e "$WORK/installed.deb" ] && [ ! -e "$WORK/record" ] && [ -z "$(ls -A "$WORK/etc/apt/sources.list.d")" ] && ! grep -v '^sudo -H [^ ]* sh .*/DEBIAN/preinst ' "$WORK/log" 2>/dev/null | grep -qE '^(sudo|apt|dpkg|box)'; }

# --- from where ---
check "install: takes the latest release" 0 "installed: box 9" inst
check "install: ...and what to try" 0 "Try: box new --name test" inst
check "install: a login that is older than its group has to be renewed first (#358)" 0 "First log out and in again: you are in the group incus-admin only from the next login on. Then: box new --name test" inst FAKE_GROUPS=users
check "install: ...its package" 0 "heavy-duty/box@9.9.9" from
# shellcheck disable=SC2016  # expands in the child shell
check "install: ...the checksum first" 0 "releases/latest box_9.9.9_all.deb.sha256 box_9.9.9_all.deb" bash -c 'sed -E "s#.*/(box_|releases/latest)#\1#" "$1" | xargs' _ "$WORK/urls"
inst BOX_REF=main >/dev/null 2>&1
check "install: no download can wait for ever (#357)" 1 "" grep -vE -e '--connect-timeout [0-9]+ .*(--speed-time|--max-time) [0-9]+' "$WORK/curls"
check "install: BOX_REF names another release" 0 "installed" inst BOX_REF=9.9.10-rc1
check "install: ...that one, without asking for the latest" 0 "heavy-duty/box@9.9.10-rc1" from
check "install: ...really" 1 "" grep latest "$WORK/urls"
check "install: BOX_REF=main is built here from its source" 0 "building it from the source" inst BOX_REF=main
check "install: ...and says so" 0 "heavy-duty/box@main" from
check "install: BOX_REPO is a fork" 1 "someone/box" inst BOX_REPO=someone/box BOX_REF=x
head -c 3000 "$WEB/releases/download/9.9.9/box_9.9.9_all.deb" > "$WORK/cut.deb"
check "install: a package that was cut short is said in words, and is exit 1 (#362)" 1 "that is no whole package of box" inst BOX_INSTALL_SOURCE="$WORK/cut.deb"
check "install: ...nothing was changed (#362)" 0 "" nothing
check "install: BOX_INSTALL_SOURCE takes a package, offline" 0 "installed" inst BOX_INSTALL_SOURCE="$WEB/releases/download/9.9.9/box_9.9.9_all.deb"
check "install: ...with no request at all" 1 "" test -e "$WORK/urls"
check "install: BOX_INSTALL_SOURCE takes a checkout" 0 "installed" inst BOX_INSTALL_SOURCE="$SRC"
check "install: ...and names it" 0 "local:$SRC" from
check "install: ...or what BOX_INSTALLED_FROM says (#250)" 0 "installed" inst BOX_INSTALL_SOURCE="$SRC" BOX_INSTALLED_FROM=bundle@7
check "install: ...as given (#250)" 0 "bundle@7" from

refused() { check "install: refuses $1" 1 "$2" inst "${@:3}"; check "install: ...with nothing changed: $1" 0 "" nothing; }
refused "a latest release that nobody names" "BOX_REF=<tag> names one" LATEST=
refused "a latest release from before the package, in words (#332)" "has no package: it is from before box was one" LATEST=https://github.com/heavy-duty/box/releases/tag/0.11.0
refused "a web that does not answer" "cannot see which release" CURL_RC=6
refused "an error that is not 'not found', instead of building something else" "(curl 6)" CURL_RC=6 BOX_REF=9.9.9
refused "a name that is nothing" "is no release, branch or commit" BOX_REF=nope
refused "a version from before the package" "Use the install.sh of that version" BOX_REF=0.11.0
refused "a source that is none" "no package and no checkout" BOX_INSTALL_SOURCE=/nowhere
D="$WEB/releases/download/9.9.9/box_9.9.9_all.deb"; cp "$D" "$WORK/good"; echo x >> "$D"
refused "a package that is not what its checksum says" "not what its checksum says. Nothing was installed." A=1
refused "...a local one too" "is not what the checksum beside it says" BOX_INSTALL_SOURCE="$D"
cp "$WORK/good" "$D"

# --- on what ---
printf 'ID=ubuntu\nVERSION_ID="24.04"\n' > "$WORK/ubuntu"
refused "a host that is not Debian 13 (#317)" "says 'ubuntu 24.04'" BOX_OS_RELEASE="$WORK/ubuntu"
refused "an install for one user, which is gone" "BOX_HOME and BOX_BIN are gone" BOX_HOME="$WORK/x"
for p in incus incus-base incus-client; do
  for st in installed config-files; do   # one that was removed has left its data
    fresh; echo "$p $st 6.0.4-2" >> "$WORK/dpkg"
    check "install: refuses another series of $p, $st (#317, #332)" 1 "has $p 6.0.4-2, and box needs Debian's Incus 7.0" again
    check "install: ...with nothing changed: $p, $st" 0 "" nothing
  done
done
ln -s stub "$B/incus"; refused "an Incus that is not Debian's (#317)" "not Debian's package" A=1; rm "$B/incus"
touch "$WORK/old"; refused "a host with a box from before the package" "$WORK/old" A=1
check "install: ...which root looks for, as other people's homes are closed (#355)" 0 "" grep -q "^sudo -H [^ ]* sh .*/DEBIAN/preinst install" "$WORK/log"
fresh; echo 'incus installed 6.0.4-2' >> "$WORK/dpkg"
check "install: ...which it names before its old Incus (#332)" 1 "$WORK/old" again
check "install: ...with nothing changed: both" 0 "" nothing
fresh; echo 'box installed 9.9.9' >> "$WORK/dpkg"
check "install: ...but where box's package is, such a file is the owner's: a masked unit (#332)" 0 "installed: box 9" again; rm "$WORK/old"
fresh; check "install: without a yes and without a terminal it says so" 1 "BOX_YES=1 means yes" setsid env -u BOX_YES PATH="$B" BOX_OS_RELEASE="$WORK/debian13" bash "$ROOT/install.sh"
check "install: ...with nothing changed" 0 "" nothing
check "install: a sudo that refuses is a failure" 1 "ERROR" inst NOSUDO=1
inst http_proxy=http://p:1 no_proxy=here >/dev/null 2>&1
check "install: a proxy gets past sudo, to apt (#357)" 0 "" grep -q '^systemd-run .*--setenv=http_proxy --setenv=no_proxy ' "$WORK/log"
check "install: root needs none" 0 "installed" inst FAKE_UID=0
check "install: ...really" 1 "" grep '^sudo' "$WORK/log"

# --- what it does ---
inst >/dev/null 2>&1
fixes() { sed 's/ install --fix-broken .*/ install -y fix/' "$WORK/log" | sed -nE 's/^apt-get .* check$/wait/p; s/^dpkg .*--configure -a$/repair/p; s/^apt-get .* update$/update/p; s/^apt-get .* install -y fix$/fix/p; s/^apt-get .* install -y .*box.deb$/install/p' | paste -sd, ; }
steps() { sed -nE 's/^apt-get -o DPkg::Lock::Timeout=300 check$/wait/p; s/^dpkg .*--configure -a$/repair/p; s/^apt-get .* update$/update/p; s/^apt-get .* install -y .*/install/p; s/^(box setup-host)$/\1/p' "$WORK/log" | paste -sd, ; }
check "install: waits for another apt, reads the sources with backports, installs, sets up" 0 "wait,update,update,install,box setup-host" steps
for v in CHECK_RC=100 AUDIT=broken; do
  inst $v >/dev/null 2>&1; check "install: finishes first what was cut short, seen by ${v%=*} (#332)" 0 "wait,repair,wait,update,update,install" steps
done
check "install: ...also where a package stopped at a changed file under /etc (#332)" 0 "installed: box 9" inst AUDIT=broken CONFFILE=1
check "install: ...one that was cut off while it was unpacked is installed again (#332)" 0 "installed: box 9" inst AUDIT=broken HALF=nftables
check "install: ...with what else it then needs, after an update (#362)" 0 "wait,repair,wait,update,fix,update,update,install" fixes
check "install: ...and nothing is removed for that (#362)" 0 "" grep -qE 'install --fix-broken --no-remove -y$' "$WORK/log"
fresh; mkdir -p "$WORK/var/lib/apt/lists"; echo x > "$WORK/var/lib/apt/lists/deb_InRelease"; : > "$WORK/var/lib/apt/lists/lock"; again AUDIT=broken HALF=nftables >/dev/null 2>&1
check "install: ...from lists that are fetched anew, as a power cut spoils them (#362)" 0 "lock" cat "$WORK/lists-then"
check "install: ...likewise where the lists themselves are what is broken (#362)" 0 "installed: box 9" inst CHECK_RC=100 LISTS_BAD=1
check "install: ...really (#362)" 0 "wait,repair,wait,update,fix" fixes
check "install: ...box too, which has no source: by the install itself (#332)" 0 "installed: box 9" inst AUDIT=broken HALF=box FIX_RC=100
check "install: ...and a package that cannot be configured ends it (#332)" 1 "ERROR" inst AUDIT=broken CONFIGURE_RC=1 FIX_RC=100
check "install: ...with what to do by hand (#362)" 1 "By hand: sudo dpkg --configure -a; sudo rm -f" inst AUDIT=broken CONFIGURE_RC=1 FIX_RC=100
check "install: ...and what apt cannot mend ends it (#332)" 1 "ERROR" inst AUDIT=broken HALF=nftables FIX_RC=100
fresh; mkdir -p "$WORK/var/lib/apt/lists"; echo x > "$WORK/var/lib/apt/lists/deb_InRelease"
check "install: an apt that is at work all that time was not cut short (#363)" 1 "Another apt or dpkg is at work on this host" again LOCKED=1 AUDIT=broken HALF=nftables
check "install: ...and nothing is done under it (#363)" 0 "wait" fixes
check "install: ...nor are its lists deleted (#363)" 0 "deb_InRelease" ls "$WORK/var/lib/apt/lists"
check "install: a package source that cannot be read does not stop it (#332)" 0 "installed: box 9" inst UPDATE_RC=100
check "install: ...and is said (#332)" 0 "could not read every package source" inst UPDATE_RC=100
fresh; mkdir -p "$WORK/etc/apt/preferences.d"; echo mine > "$WORK/etc/apt/preferences.d/box-incus.pref"; again >/dev/null 2>&1
check "install: a pin that was edited stays (#332)" 0 "mine" cat "$WORK/etc/apt/preferences.d/box-incus.pref"
# In its first half minute a power cut leaves files that were just written empty (#362).
fresh; mkdir -p "$WORK/etc/apt/preferences.d" "$WORK/var/lib/apt/lists"; : > "$WORK/etc/apt/preferences.d/box-incus.pref"; : > "$WORK/etc/apt/sources.list.d/box-backports.sources"
for f in lock deb_InRelease; do : > "$WORK/var/lib/apt/lists/$f"; done; echo x > "$WORK/var/lib/apt/lists/deb_Packages"; again SUITES=trixie-backports >/dev/null 2>&1
check "install: an empty pin is written again (#362)" 0 "" cmp "$ROOT/deb/etc/apt/preferences.d/box-incus.pref" "$WORK/etc/apt/preferences.d/box-incus.pref"
check "install: ...so is the source (#362)" 0 "" cmp "$ROOT/host/box-backports.sources" "$WORK/etc/apt/sources.list.d/box-backports.sources"
check "install: ...and empty lists go, with the rest, or apt takes them for good (#362)" 0 "lock" ls "$WORK/var/lib/apt/lists"
check "install: ...really (#362)" 1 "" grep deb_ <(ls "$WORK/var/lib/apt/lists")
fresh; mkdir -p "$WORK/etc/apt/preferences.d"; echo mine > "$WORK/etc/apt/preferences.d/box-incus.pref"; again >/dev/null 2>&1
check "install: ...as dpkg is told too, for want of a terminal (#332)" 0 "" grep -q 'install -y .*--force-confdef .*--force-confold' "$WORK/log"
inst >/dev/null 2>&1
check "install: removes nothing, repairs what is there, and can go back" 0 "" grep -qE 'install -y --no-remove --reinstall --allow-downgrades .*/box\.deb$' "$WORK/log"
check "install: the pin is there for apt (#317)" 0 "" cmp "$ROOT/deb/etc/apt/preferences.d/box-incus.pref" "$WORK/etc/apt/preferences.d/box-incus.pref"
check "install: ...and Debian's backports (#317)" 0 "" cmp "$ROOT/host/box-backports.sources" "$WORK/etc/apt/sources.list.d/box-backports.sources"
check "install: a host that has them gets no second source (#317)" 0 "installed" inst SUITES=trixie-backports
check "install: ...really (#317)" 1 "" test -e "$WORK/etc/apt/sources.list.d/box-backports.sources"
inst BOX_STORAGE_SIZE=200GiB >/dev/null 2>&1; check "install: BOX_STORAGE_SIZE reaches the host setup (#340)" 0 "" grep -qx "size 200GiB" "$WORK/log"
check "install: BOX_SKIP_SETUP_HOST stops after the package" 0 "Before the first box: box setup-host" inst BOX_SKIP_SETUP_HOST=1
check "install: ...really" 1 "" grep 'box setup-host' "$WORK/log"
check "install: a host setup that fails is exit 3, and box stays (#313)" 3 "Fix the error above, then run: box setup-host" inst SETUP_RC=1
check "install: an apt that fails is exit 1" 1 "apt did not install the package" inst APT_CUT=1
check "install: ...with nothing left in TMPDIR" 0 "" test -z "$(ls -A "$WORK/tmp")"

# --- the record of the host as it was (#321) ---
inst >/dev/null 2>&1; has() { grep -qx "$1" "$WORK/record/host-record"; }
for k in 'format 1' 'sysctl net/ipv4/ip_forward 0' 'package box' 'package incus' 'package lxcfs' 'orphan dusty' 'made-subid subuid' 'made-group incus' accounts-done; do
  check "record: has: $k (#321)" 0 "" has "$k"
done
for k in 'package libold' incus-was-here 'made-user root'; do check "record: ...and not: $k (#321)" 1 "" has "$k"; done
check "record: the packages before apt brings them (#321)" 0 "package lxcfs" grep -x 'package lxcfs' "$WORK/at-install"
rec() { grep -v '^format\|^orphan' "$WORK/record/host-record"; }
check "record: ...and what was here before (#332)" 0 "" has 'had-package libold'
cp "$WORK/record/host-record" "$WORK/first"; again >/dev/null 2>&1
check "record: a second install changes nothing in it (#321)" 0 "" cmp "$WORK/first" "$WORK/record/host-record"
# The host lives on between two tries: a package and an account of its owner's.
lives_on() { echo 'uidmap installed 1' >> "$WORK/dpkg"; echo 'lxcfs installed 6' >> "$WORK/dpkg"; echo 'myapp:x:990:' >> "$WORK/etc/group"; echo 1 > "$WORK/sys/net/ipv4/ip_forward"; }
inst APT_CUT=1 >/dev/null 2>&1; echo 1 > "$WORK/sys/net/ipv4/ip_forward"; again >/dev/null 2>&1
check "record: nor does one after a power cut in dpkg, whose Incus is half there (#321)" 0 "sysctl net/ipv4/ip_forward 0" rec
check "record: ...which still notes the accounts (#321)" 0 "" has 'made-group incus'
check "record: ...and marks what apt had no time to mark, but not box (#321)" 0 "apt-mark auto lxcfs" grep '^apt-mark' "$WORK/log"
# Between a cut install and the next one the owner makes an account, and asks for a package.
inst APT_CUT=1 >/dev/null 2>&1; echo 'uidmap installed 1' >> "$WORK/dpkg"; echo 'package uidmap' >> "$WORK/record/host-record"; echo lxcfs > "$WORK/auto"
echo 'myapp:x:990:' >> "$WORK/etc/group"; again >/dev/null 2>&1
check "record: ...but no account that none of its packages makes (#332)" 1 "" has 'made-group myapp'
check "record: ...the one that a package makes, still (#332)" 0 "" has 'made-group incus'
check "record: ...nor does it take the mark from what the owner asked apt for (#332)" 1 "" grep '^apt-mark auto' "$WORK/log"
{ echo lxcfs; seq 200000; } > "$WORK/auto"; again >/dev/null 2>&1   # more than a pipe holds, with the match in front
check "record: ...also where apt has marked very much (#357)" 1 "" grep '^apt-mark auto' "$WORK/log"
inst APT_FAILS=1 >/dev/null 2>&1
check "record: an apt that failed before dpkg ran leaves no mark of it (#332)" 1 "" has apt-began
lives_on; again >/dev/null 2>&1
check "record: ...so the next install begins it anew (#332)" 0 "had-package uidmap" rec
check "record: ...with the accounts as they are now (#332)" 0 "had-group myapp" rec
check "record: ...none of them box's (#332)" 1 "" has 'made-group myapp'
check "record: ...and the kernel settings (#332)" 0 "sysctl net/ipv4/ip_forward 1" rec
inst APT_CUT=1 >/dev/null 2>&1; echo 'libold installed 1.0' > "$WORK/dpkg"; lives_on; sed -i /^lxcfs/d "$WORK/dpkg"; again >/dev/null 2>&1
check "record: anew too when all that a cut install left was removed (#332)" 0 "had-group myapp" rec
gone() { sed -i "/^box \|^$1 /d" "$WORK/dpkg"; lives_on; again >/dev/null 2>&1; rec; }
inst >/dev/null 2>&1; gone none >/dev/null; check "record: box removed and its Incus still here: kept (#332)" 1 "" has 'had-group myapp'
inst >/dev/null 2>&1; check "record: box and Incus removed: begun anew (#332)" 0 "had-group myapp" gone incus-base
fresh; echo 'incus-base installed 7.0.2-1' >> "$WORK/dpkg"; again >/dev/null 2>&1
check "record: an Incus that was there is noted as such, also without its command (#321, #332)" 0 "" has incus-was-here
fresh; echo 'incus-client installed 7.0.2-1' >> "$WORK/dpkg"; ln -s stub "$B/incus"; again >/dev/null 2>&1; rm "$B/incus"
check "record: a client alone is none (#332)" 1 "" has incus-was-here
fresh; mkdir -p "$WORK/var/lib/incus/database"; again >/dev/null 2>&1
check "record: the data of an Incus that was removed is one (#332)" 0 "" has incus-was-here
fresh; echo 'incus-base installed 7.0.2-1' >> "$WORK/dpkg"
check "install: goes through where box is all that is new (#332)" 0 "installed: box 9" again ONLY_BOX=1
fresh; printf '%s\n' 'box installed 9' 'incus-base installed 7.0.2-1' >> "$WORK/dpkg"; again >/dev/null 2>&1
check "record: none for a host that has box already, as nobody knows what was before (#321)" 1 "" test -e "$WORK/record/host-record"
# The part with apt is a unit's (#332).
fresh; again HANGS_UP=1 2>&1 | cat >/dev/null   # until the unit has ended
check "install: goes on when its caller is gone: box is there (#332)" 0 "box installed" grep '^box' "$WORK/dpkg"
check "install: ...as it is a unit's, with the package where the caller deletes nothing (#332)" 0 "" grep -qE "install -y .* $WORK/run/box-install\.[^/]*/box\.deb\$" "$WORK/log"
check "install: ...the record is whole (#332)" 0 "" has accounts-done
nothing_left() { [ -z "$(find "$WORK/run" -name 'box-install.*' -type d)" ]; }
check "install: ...and its files under /run are gone (#332)" 0 "" nothing_left
inst APT_CUT=1 >/dev/null 2>&1; check "install: ...also when apt failed (#332)" 0 "" nothing_left
fresh; check "install: what apt says reaches the terminal (#332)" 1 "from apt" again SAYS="from apt" APT_CUT=1
mv "$B/tail" "$B/tail.real"; printf '#!/bin/sh\nexit 0\n' > "$B/tail"; chmod +x "$B/tail"
fresh; check "install: ...also with a tail that ends too early, as Ubuntu's does (#332)" 1 "from apt" again SAYS="from apt" APT_CUT=1
mv "$B/tail.real" "$B/tail"
fresh; check "install: does not begin beside an uninstall (#332)" 1 "is at work on this host" again UNINSTALLS=1
check "install: ...and changes nothing (#332)" 1 "" grep -E '^(apt|dpkg|box)' "$WORK/log"
# Two at once: the second waits for the lock, which nothing that was started keeps.
two() { fresh; (flock 9; sleep 1; echo first >> "$WORK/log") 9>"$WORK/run/box-install.lock" & sleep 0.3; env PATH="$B" BOX_ETC="$WORK/etc" BOX_VAR="$WORK/var" BOX_RUN="$WORK/run" \
  BOX_HOST_RECORD="$WORK/record/host-record" BOX_PROC_SYS="$WORK/sys" bash "$WORK/tree/usr/share/box/host/apt-install.sh" "$WEB/releases/download/9.9.9/box_9.9.9_all.deb" >/dev/null 2>&1; wait; grep -v ^systemd-run "$WORK/log" | head -n 1; }
dpkg-deb -R "$WEB/releases/download/9.9.9/box_9.9.9_all.deb" "$WORK/tree"
check "install: a second one at the same time waits for the first (#332)" 0 "first" two

for w in 'latest release' 'BOX_REF=0.12.0' 'BOX_REF=main' 'BOX_INSTALL_SOURCE'; do
  check "README: documents $w" 0 "" grep -qF "$w" "$ROOT/README.md"
done

echo "---"
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
