# shellcheck shell=bash
# Sourced by apt-install.sh, which begins the record, by setup-host.sh, and by uninstall.sh (#321).
#
# What box changed on this host, a line each, "<kind> <value...>", for 'box
# uninstall --everything'. Written BEFORE the change, so that a run cut short leaves
# too much in it and never too little: the uninstall looks at the host itself too.
#   format 1
#   incus-was-here        Incus's daemon, or data of one, was there before box, so it stays
#   had-package <name>    installed before
#   apt-began             dpkg was about to run, for box
#   sysctl <key> <value>  the value before Incus changed it
#   had-user, had-group   the accounts that were there before
#   made-user, made-group what the packages added; complete once accounts-done is there
#   made-subid subuid     root's range in /etc/subuid is Incus's; the same for subgid
#   made-dir <path>       a directory that a package makes and leaves
#   orphan <package>      apt would already have removed it as no longer needed
#   package <name>        apt was about to install it, for box. apt's marks alone do not
#                         tell: they do not know what was there before (#332)
#   group <user> <group>  a membership
#   enabled <unit>        was not enabled
#   incus-init <what>     pool, profile or network: given to an Incus that was there
#   disk <device>         was formatted for the boxes
box_record="${BOX_HOST_RECORD:-/etc/box/host-record}"   # settable for the tests
box_etc="${BOX_ETC:-/etc}"                              # likewise

no_uninstall() {   # neither an install nor a host setup beside 'box uninstall --everything'
  ! systemctl is-active --quiet box-uninstall 2>/dev/null ||
    { echo "ERROR: 'box uninstall --everything' is at work on this host. To follow it: sudo box uninstall --everything" >&2; exit 1; }
}

# settle <file>: stdin into it, whole or not at all, also over a power cut. A file that
# is written in place can be empty after one, and the next run would trust that (#360).
settle() {
  cat > "$1.new" || return 1
  [ ! -e "$1" ] || chmod --reference="$1" "$1.new" || return 1
  sync "$1.new" && mv -f -- "$1.new" "$1" && sync "$(dirname "$1")"
}

# record: the lines on stdin that are not there yet. Nothing on a host without a record.
record() {
  local new
  [ -e "$box_record" ] || { cat >/dev/null; return 0; }
  new="$(grep -vxF -f "$box_record" || true)"
  [ -z "$new" ] || printf '%s\n%s\n' "$(cat "$box_record")" "$new" | settle "$box_record"
}
present() {   # those of $@ that dpkg has on the host, whole or half
  [ "$#" -gt 0 ] || return 0
  { dpkg-query -W -f '${Package} ${db:Status-Status}\n' "$@" 2>/dev/null || true; } | awk '$2 != "not-installed" && $2 != "config-files" { print $1 }'
}
recorded() { sed -n "s/^$1 //p" "$box_record"; }   # the values of one kind

accounts() {   # "user <name>" and "group <name>", system ones only: people make the others
  awk -F: '$3 < 1000 { print "user " $1 }' "$box_etc/passwd"
  awk -F: '$3 < 1000 { print "group " $1 }' "$box_etc/group"
}
new_accounts() {   # those that came since the record was begun
  accounts | sed 's/^/had-/' | { grep -vxF -f "$box_record" || true; } | sed 's/^had-/made-/'
}
# package_accounts <packages>: "user <name>" and "group <name>", the new ones that a script
# of these packages makes. What somebody else made since the record was begun is new too.
package_accounts() {
  local kind name f pkg info="${BOX_VAR:-/var}/lib/dpkg/info"
  while read -r kind name; do
    for pkg; do
      for f in "$info/$pkg.postinst" "$info/$pkg":*.postinst; do
        if grep -qsE 'adduser|useradd|addgroup|groupadd|systemd-sysusers' "$f" && grep -qw -- "$name" "$f"; then
          echo "$kind $name"; continue 3
        fi
      done
    done
  done < <(new_accounts | sed 's/^made-//')
}

# The values that Incus sets when it brings up a bridge (network_utils.go and
# driver_bridge.go of 7.0), and the one of its package's sysctl.d file. The first
# of each family resets others when it is written, so it stands first.
sysctls() {
  ( cd "${BOX_PROC_SYS:-/proc/sys}" && for k in net/ipv4/ip_forward net/ipv4/conf/all/accept_redirects net/ipv4/conf/*/forwarding \
      net/ipv6/conf/all/forwarding net/ipv6/conf/*/forwarding net/ipv6/conf/*/accept_ra \
      fs/inotify/max_user_instances; do
      [ ! -r "$k" ] || echo "sysctl $k $(cat "$k")"
    done ) | awk '!seen[$0]++'
}

# An Incus of this host's own. The client alone is none: it may be for another host. The
# data alone is: incus-base would take it over, and its purge deletes it.
own_incus() { [ -e "${BOX_VAR:-/var}/lib/incus/database" ] || [ -n "$(present incus-base)" ]; }

# Whether the record that is there tells how the host was before box. It does not when that
# install came to nothing, or all of it is gone: the host has lived on since. So:
#   box is here                     it does
#   dpkg never ran for box          it does not: a lock, a source, a download
#   dpkg was cut short in it        it does, while one of the recorded packages is here
#   it was done, and box removed    it does, while Incus is here
record_holds() {
  [ -e "$box_record" ] || return 1
  [ -z "$(present box)" ] || return 0
  grep -qx apt-began "$box_record" || return 1
  # shellcheck disable=SC2046  # package names
  if grep -qx accounts-done "$box_record"; then [ -n "$(present incus-base)" ]
  else [ -n "$(present $(recorded package))" ]; fi
}

# The packages that dpkg left halfway. Anybody may ask. An apt at work has some for a moment.
unfinished() {
  dpkg-query -W -f '${Package} ${db:Status-Status} ${db:Status-Eflag}\n' | awk '$2 ~ /^(unpacked|half-)/ || $3 == "reinstreq" { print $1 }' | sort -u
}
# After a power cut or a kill, apt wants 'dpkg --configure -a' first. dpkg does not wait
# for another apt, as on a server in its first minutes. 'apt-get check' does: it takes the
# lock, and fails when dpkg was cut short. An apt that is at work for longer than that has
# not been cut short: then nothing is touched (#363).
locked=""
cut_short() {
  local said
  locked=""
  if said="$(LC_ALL=C apt-get -o DPkg::Lock::Timeout=300 check 2>&1 >/dev/null)"; then [ -n "$(dpkg --audit)" ]; return; fi
  [ -z "$said" ] || printf '%s\n' "$said" >&2
  [[ "$said" != *"is another process using it"* ]] || { locked=1; return 1; }
}
# A power cut can leave the package lists that were just fetched empty. apt takes them for
# good, and fetches none again before their release file goes too (#362). So all go, or with
# 'all' in any case. True when they do: $mend is for the update that has to follow, which
# deletes them when it has the lock, and not under another one that is at work (#363).
apt_lists="${BOX_VAR:-/var}/lib/apt/lists"
mend=()
mend_lists() {
  mend=()
  [ "${1:-}" = all ] || [ -n "$(find "$apt_lists" -maxdepth 1 -name '*_*' -type f -size 0 2>/dev/null)" ] || return 1
  mend=(-o "APT::Update::Pre-Invoke::=rm -f $apt_lists/*_*")
}
# box itself was cut off while it was unpacked. It has no source, so apt can mend it no more
# than remove it, and only install.sh brings its package (#363).
half_box() { [ "$(dpkg-query -W -f '${db:Status-Eflag} ${binary:Package}\n' | sed -n 's/^reinstreq //p')" = box ]; }
get_box="curl -fsSL https://raw.githubusercontent.com/heavy-duty/box/main/install.sh | bash"
by_hand() {   # where repair_dpkg cannot be run, or fails
  if half_box; then echo "box itself is half unpacked, and only its installer mends that: $get_box"
  else echo "By hand: sudo dpkg --configure -a; sudo rm -f $apt_lists/*_*; sudo apt-get update; sudo apt-get -f install"; fi
}
not_repaired() {
  if [ -n "$locked" ]; then echo "Another apt or dpkg is at work on this host. Wait for it to end"
  else echo "What was cut off could not be finished, and the reason stands above. $(by_hand)"; fi
}
repair_dpkg() {
  cut_short || { [ -z "$locked" ]; return; }
  echo "Finishing what was cut short here before: dpkg --configure -a"
  # Nobody is asked about a changed file under /etc, whichever package stopped there:
  # the owner's stays, as in the install itself.
  dpkg --force-confdef --force-confold --configure -a </dev/null || true
  cut_short 2>/dev/null || { [ -z "$locked" ]; return; }
  # One that was cut off while it was unpacked can only be installed again. For box itself
  # that is what follows, or it says so.
  ! half_box || return 0
  # Without names: a new incus-base also needs the new incus-client (#362).
  mend_lists all
  apt-get -o DPkg::Lock::Timeout=300 "${mend[@]}" update || true
  apt-get -o DPkg::Lock::Timeout=300 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
    install --fix-broken --no-remove -y </dev/null
}

begin_record() {
  local d text
  text="$(
    echo "format 1"
    if own_incus; then echo incus-was-here; else sysctls; fi
    accounts | sed 's/^/had-/'
    for d in subuid subgid; do grep -qs '^root:' "$box_etc/$d" || echo "made-subid $d"; done
    [ -d "$box_etc/dnsmasq.d" ] || echo "made-dir $box_etc/dnsmasq.d"
    dpkg-query -W -f '${db:Status-Status} ${Package}\n' | sed -n 's/^installed /had-package /p'
    apt-get -s autoremove 2>/dev/null | sed -n 's/^Remv \([^ ]*\).*/orphan \1/p'
  )"
  printf '%s\n' "$text" | settle "$box_record"
}
