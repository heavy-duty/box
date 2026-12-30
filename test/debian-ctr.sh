#!/usr/bin/env bash
# debian-ctr.sh — a Debian 13 system in a container on a CI runner, for boxes that
# are VMs (#317). They run on the runner's own KVM. In debian-vm.sh's VM they
# would be a level deeper, and hang there on GitHub's AMD machines.
#
#   test/debian-ctr.sh up             # start it, and copy this checkout into ~/box
#   test/debian-ctr.sh run <script>   # run a script in it, from ~/box
#
# ci.yml gives its steps 'run' as their shell. For CI only: the container is
# privileged, and it goes away with the runner.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

up() {
  # Before the container starts, because it gets the devices that are there then.
  for m in kvm vhost_vsock vhost_net btrfs loop; do
    sudo modprobe "$m" || echo "no module $m on this runner" >&2
  done
  for n in $(seq 0 31); do [ -e "/dev/loop$n" ] || sudo mknod "/dev/loop$n" b 7 "$n"; done
  docker build -t debian13 - <<'EOF'
FROM debian:13
RUN apt-get update && apt-get install -y systemd-sysv dbus sudo iproute2 kmod procps e2fsprogs curl ca-certificates python3 \
  && rm /usr/sbin/policy-rc.d
EOF
  docker run -d --name debian13 --hostname debian13 --privileged --cgroupns=private \
    --tmpfs /run --tmpfs /run/lock -v /var/lib/incus -v /lib/modules:/lib/modules:ro \
    debian13 /sbin/init
  local try
  for try in $(seq 1 30); do
    if docker exec debian13 test -S /run/dbus/system_bus_socket; then break; fi
    if [ "$try" -eq 30 ]; then echo "systemd does not start in the container" >&2; docker logs debian13 >&2; exit 1; fi
    sleep 1
  done
  timeout 60 docker exec debian13 systemctl is-system-running --wait || true
  tar -C "$root" -cz . | docker exec -i debian13 sh -c 'mkdir /root/box && tar -C /root/box -xz'
  docker exec debian13 sh -c '. /etc/os-release; echo "$PRETTY_NAME, kernel $(uname -r)"
    free -h; df -h /; ls -l /dev/kvm /dev/vhost-vsock /dev/vsock' || true
}

case "${1:-}" in
  up) up ;;
  run) docker exec -i debian13 sh -c 'cat > /root/step.sh' < "$2"
       docker exec -w /root/box -e GITHUB_WORKSPACE=/root/box -e USER=root -e HOME=/root debian13 bash -e /root/step.sh </dev/null ;;
  *) echo "usage: debian-ctr.sh up | run <script>" >&2; exit 2 ;;
esac
