# shellcheck shell=bash
# Sourced by setup-host.sh and drill/doctor.sh.
#
# The doors of 'box expose', one "<ip> <port> <box>" a line, read from the boxes
# and not from the ACL: a rule there says nothing of who wrote it. In the default
# project alone: 'box expose' is the admin's, and a granted user could give an
# instance in their own project a device of that name and any address (#312).
doors() {   # fails when Incus does not answer; the ip is "-" where a door has none
  local names name devices d ip
  names="$(incus --project default list user.box=1 -f csv -c n)" || return 1
  for name in $names; do
    devices="$(incus --project default config device list "$name")" || return 1
    for d in $devices; do
      [[ "$d" =~ ^expose-[0-9]+$ ]] || continue
      ip=""   # with no eth0 of its own, or with one that has no address
      if grep -qx eth0 <<<"$devices"; then
        ip="$(incus --project default config device get "$name" eth0 ipv4.address)" || return 1
      fi
      echo "${ip:--} ${d#expose-} $name"
    done
  done
}
