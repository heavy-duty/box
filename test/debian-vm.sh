#!/usr/bin/env bash
# debian-vm.sh — a Debian 13 VM on a CI runner, because box's hosts are Debian 13
# and the runners are not (#317).
#
#   test/debian-vm.sh up             # boot it, and copy this checkout into ~/box
#   test/debian-vm.sh run <script>   # run a script in it, from ~/box
#   test/debian-vm.sh reboot         # and wait until it is up again
#
# ci.yml gives its steps 'run' as their shell. Plain QEMU on Debian's own cloud
# image: no second Incus on the runner, and no firewall between the two. For CI
# only: it installs packages, and the VM goes away with the runner.
#
# What stands in single quotes expands in the VM.
# shellcheck disable=SC2016
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
dir="${RUNNER_TEMP:?for CI runners only}/debian-vm"
vm() {
  ssh -i "$dir/key" -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o LogLevel=ERROR -o ConnectTimeout=5 -o ServerAliveInterval=30 ci@127.0.0.1 "$@"
}

up() {
  local img=debian-13-genericcloud-amd64.qcow2 url=https://cloud.debian.org/images/cloud/trixie/latest
  sudo apt-get update
  sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    qemu-system-x86 qemu-utils cloud-image-utils
  mkdir -p "$dir"; cd "$dir"
  curl -fsSL --retry 3 -O "$url/$img" -O "$url/SHA512SUMS"
  grep " $img\$" SHA512SUMS | sha512sum -c -
  qemu-img resize "$img" 120G   # not used before something writes: the pool is reserved in it (#340)
  ssh-keygen -q -t ed25519 -N '' -f key
  printf '%s\n' '#cloud-config' 'users:' '  - name: ci' '    shell: /bin/bash' \
    '    sudo: ALL=(ALL) NOPASSWD:ALL' "    ssh_authorized_keys: ['$(cat key.pub)']" > user-data
  cloud-localds seed.img user-data
  sudo qemu-system-x86_64 -enable-kvm -cpu host -smp "$(nproc)" -m 12G \
    -drive "file=$img,if=virtio,cache=unsafe" -drive file=seed.img,if=virtio,format=raw \
    -nic user,model=virtio-net-pci,ipv6=off,hostfwd=tcp:127.0.0.1:2222-:22 \
    -display none -serial "file:$dir/console" -daemonize
  local try
  for try in $(seq 1 60); do
    if vm true 2>/dev/null; then break; fi
    if [ "$try" -eq 60 ]; then
      echo "the VM does not answer; its console:" >&2; sudo tail -n 60 console >&2; exit 1
    fi
    sleep 5
  done
  vm 'cloud-init status --wait' || true
  tar -C "$root" -cz . | vm 'mkdir box && tar -C box -xz'
  vm '. /etc/os-release; echo "$PRETTY_NAME, kernel $(uname -r)"; free -h; df -h /' || true
}

case "${1:-}" in
  up) up ;;
  # -e as GitHub's own shell has it, and no input, so that no command eats the script.
  run) vm 'cat > /tmp/step.sh' < "$2"
       vm 'cd box && GITHUB_WORKSPACE="$PWD" bash -e /tmp/step.sh' </dev/null ;;
  reboot)
    was="$(vm cat /proc/sys/kernel/random/boot_id)"
    vm sudo systemctl reboot || true
    for try in $(seq 1 60); do
      now="$(vm cat /proc/sys/kernel/random/boot_id 2>/dev/null)" || now=""
      if [ -n "$now" ] && [ "$now" != "$was" ]; then break; fi
      if [ "$try" -eq 60 ]; then echo "the VM is not back after its reboot" >&2; exit 1; fi
      sleep 5
    done
    vm systemctl is-system-running --wait || true ;;
  *) echo "usage: debian-vm.sh up | run <script> | reboot" >&2; exit 2 ;;
esac
