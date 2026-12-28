# shellcheck shell=bash
# Sourced by setup-host.sh, which writes the record, and by uninstall.sh (#321).
#
# What host setup changed on this host, a line each, "<kind> <value...>", for 'box
# uninstall --everything'. Written BEFORE the change, so that a run cut short leaves
# too much in it and never too little: the uninstall looks at the host itself too.
#   format 1
#   incus-was-here        Incus was there before box, so it stays
#   sysctl <key> <value>  the value before Incus changed it
#   had-user, had-group   the accounts that were there before
#   made-user, made-group what the packages added; complete once accounts-done is there,
#                         and then the packages are marked as dependencies
#   made-subid subuid     root's range in /etc/subuid is Incus's; the same for subgid
#   made-dir <path>       a directory that a package makes and leaves
#   orphan <package>      apt would already have removed it as no longer needed
#   package <name>        apt was about to install it, for box
#   group <user> <group>  a membership
#   enabled <unit>        was not enabled
#   incus-init <what>     pool, profile or network: given to an Incus that was there
#   disk <device>         was formatted for the boxes
box_record="${BOX_HOST_RECORD:-/etc/box/host-record}"   # settable for the tests
box_etc="${BOX_ETC:-/etc}"                              # likewise

# record: the lines on stdin that are not there yet. Nothing on a host without a record.
record() {
  local new
  [ -e "$box_record" ] || { cat >/dev/null; return 0; }
  new="$(grep -vxF -f "$box_record" || true)"
  [ -z "$new" ] || $SUDO tee -a "$box_record" <<<"$new" >/dev/null
  $SUDO sync "$box_record"
}
recorded() { sed -n "s/^$1 //p" "$box_record"; }   # the values of one kind

accounts() {   # "user <name>" and "group <name>", system ones only: people make the others
  awk -F: '$3 < 1000 { print "user " $1 }' "$box_etc/passwd"
  awk -F: '$3 < 1000 { print "group " $1 }' "$box_etc/group"
}
new_accounts() {   # those that came since the record was begun
  accounts | sed 's/^/had-/' | { grep -vxF -f "$box_record" || true; } | sed 's/^had-/made-/'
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

begin_record() {   # $1 = the Incus that is here, or nothing
  local d text
  text="$(
    echo "format 1"
    if [ -n "$1" ]; then echo incus-was-here; else sysctls; fi
    accounts | sed 's/^/had-/'
    for d in subuid subgid; do grep -qs '^root:' "$box_etc/$d" || echo "made-subid $d"; done
    [ -d "$box_etc/dnsmasq.d" ] || echo "made-dir $box_etc/dnsmasq.d"
    apt-get -s autoremove 2>/dev/null | sed -n 's/^Remv \([^ ]*\).*/orphan \1/p'
  )"
  $SUDO tee "$box_record.new" <<<"$text" >/dev/null
  $SUDO sync "$box_record.new"
  $SUDO mv "$box_record.new" "$box_record"
}
