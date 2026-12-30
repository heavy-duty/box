# box

[![rehearsal on tonight's Incus 7.0](https://github.com/heavy-duty/box/actions/workflows/ci.yml/badge.svg?event=schedule)](https://github.com/heavy-duty/box/actions/workflows/ci.yml?query=event%3Aschedule)

**Headless, trust-less, throwaway dev VMs.** One command mints a fresh,
network-isolated Incus box. **box provisions and manages VMs, and it does not
converge them** ([#214](https://github.com/heavy-duty/box/issues/214)): every
box comes up blank — one thin seed and no user but root — and what it becomes is
installed inside it, by you, afterwards. The box is the product — you log in and
work; destroying it loses nothing you didn't push.

**Strictly creds-free.** A box ships with a thin seed and **no** credentials —
no agent token, no git PAT, nothing. What converges it is yours to run, and you
authenticate interactively _inside_ the box. The tool never stores or injects a
secret. That
means there's nothing shared or committed, so it's safe for multiple operators
out of the box.

**Sizes say what a box gets.** `--size small|medium|large` is a resource
bundle and explicit resource flags win. The network and every security flag
live in a shared profile neither can touch, so a blank box has nobody home —
not a box with the safety off.

**The tool knows nothing about your projects.** You just `git clone` inside a
box. A repo can ship an optional [`.box/`](docs/box-recipe.md)
runbook that the coding agent you converged onto the box reads and acts on —
there is no `install` step and no host-run setup. See
[docs/box-design.md](docs/box-design.md) for the design rationale.

## Install

### The one command

On a fresh Debian 13, as a user with `sudo` or as root:

```sh
curl -fsSL https://raw.githubusercontent.com/heavy-duty/box/main/install.sh | bash
```

It installs the **latest release** as a Debian package, `box_<version>_all.deb`, for
the whole host ([#332](https://github.com/heavy-duty/box/issues/332)):

1. It downloads the package's checksum and the package from the GitHub release, and
   checks one against the other before anything is installed.
2. It gives `apt` what Incus 7.0 needs: Debian's backports, where the host has none,
   and box's pin. Then `apt` installs the package with Incus and the rest.
3. It asks whether to set this machine up as a box host, and runs `box setup-host`.

`BOX_REF` picks another version. A release is downloaded; a branch or commit is built
into a package on your host, which is for development:

```sh
curl -fsSL https://raw.githubusercontent.com/heavy-duty/box/main/install.sh | BOX_REF=0.12.0 bash
curl -fsSL https://raw.githubusercontent.com/heavy-duty/box/main/install.sh | BOX_REF=main bash
```

| Variable | |
| --- | --- |
| `BOX_YES=1` | Yes to every question: for CI, images and other programs. |
| `BOX_SKIP_SETUP_HOST=1` | Stops after the package. `box setup-host` later. |
| `BOX_INSTALL_SOURCE=<file or directory>` | A `box_….deb`, or a checkout of box, that is there already. |
| `BOX_REPO=<owner/repo>` | A fork. |
| `BOX_STORAGE_SIZE`, `BOX_STORAGE_SOURCE`, `BOX_SUBNET`, `BOX_DNS` | For the host setup, see below. |

It exits 1 when box was not installed, and 3 when it was and the host setup failed.
The package is installed in a systemd unit, so a lost connection does not cut that off.
The same command again repairs an install that a power cut or an error ended halfway.

### Updating box

Run the same command again. It installs the latest release over the one that is there.
Boxes keep running, open sessions stay open, and the new version's firewall rules are
loaded in one step. With `BOX_REF` it also goes back to an older version.

Nothing updates box by itself. There is no `apt` repository of box, so `apt upgrade` and
`unattended-upgrades` leave it as it is, and [`box updates`](#one-time-host-setup-debian-13)
is about Incus, not box. A box made by one version stays when you install another; while
box is `0.x`, do not count on an older box having all of a new version, or on importing
its exports ([#66](https://github.com/heavy-duty/box/issues/66),
[#329](https://github.com/heavy-duty/box/issues/329)).

**Before 0.12.0** box was no package. The installer does not take such an install over:
it stops, names what it found, and changes nothing. Start with a fresh Debian 13, or
remove the old box with itself first: `box uninstall --all --purge-host`.

### Without GitHub, or by hand

Take the package, its checksum and `install.sh` to the server, by scp, USB or another
route that you trust:

```sh
BOX_INSTALL_SOURCE=./box_0.12.0_all.deb bash install.sh
```

A checksum beside the package is checked. This needs no GitHub, but the host still gets
Incus from Debian, and `box new` its image from an Incus remote.

Where box is installed, its pin and source are there, and `apt` alone will do:
`sudo apt install ./box_0.13.0_all.deb`. On a new host it will not: Incus 7.0 is only in
backports, and `box uninstall --everything` goes by a record that `install.sh` makes.

## One-time host setup (Debian 13)

The installer already does this. Run it directly to set up a host you
installed with `BOX_SKIP_SETUP_HOST=1`, or to re-apply the stack by hand:

```sh
box setup-host   # one run is enough
```

A host is a Debian 13 that has no Incus yet. box runs on Incus 7.0 LTS, which
comes with box's package from Debian's backports
([#317](https://github.com/heavy-duty/box/issues/317)). On another system, or on
a host whose Incus is not 7.0 or not Debian's package, `install.sh` stops before it
changes anything: box does not migrate a host, so recreate it.

From then on the host updates Incus by itself. `box-incus-update.timer` runs
once a day, between 05:00 and 06:00 (within an hour of the next boot if the host was off then), and installs the newest 7.0 build in backports,
Incus's own packages and nothing else. Running boxes keep running through it, but
an install restarts Incus, and that ends every open `box shell` and `box exec`, and
waits minutes for a running export, import or copy of a box, and cuts off a file copy
(`box cp`, `incus file`) and the file of an import or export on its way. So a new build waits for the first night
on which there is none of these, in any project
([#323](https://github.com/heavy-duty/box/issues/323)). For the half minute or so of
the install box can change nothing, and a `box new` may fail.

```sh
box updates               # on or off, the last run and how it ended, the build that waits
box updates off           # no nightly update; stays off after the next box setup-host
box updates on
box updates now           # install at once; with a session open or a task running: refused, exit 3, all named
box updates now --force   # install at once, whatever runs
```

`box doctor` reports an update that failed, one that a power cut left halfway, and a build
that has waited 7 days. The next run, at night or with `now`, finishes one left halfway.
`off` it names as a choice, not as a fault. What a night did is in
`journalctl -u box-incus-update`. `now` runs in a unit of systemd too, so a lost
connection does not end it: `box updates` says how it ended.

- box does not know whether a session works or idles, so it never ends one by itself.
  A program that knows stops handing out work, waits for its sessions to end, and
  runs `box updates now`.
- A session opened between the look and the restart, some seconds, still ends.
  So does a file copy that began less than 20 seconds before the install.
- A `box exec` or `box shell` that is ended so exits with 119, and its command may go
  on running in the box ([#337](https://github.com/heavy-duty/box/issues/337)).
- The host that is always busy gets Incus's fixes late, until somebody makes room.

The files are box's package's, but for two: `/etc/apt/sources.list.d/box-backports.sources`,
only on a host without backports, and `/var/lib/box/incus-update`, how the last run ended
and the build that waits. `/etc/apt/preferences.d/box-incus.pref` takes Incus only as 7.0,
from wherever apt has it.

box does not touch the updates of any other package.

Idempotent. Creates the isolation stack: the `boxnet` NAT
bridge (sibling-name resolution off, resolver pinned to public upstreams —
`BOX_DNS="9.9.9.9 1.0.0.1"` names others, which later runs keep;
`BOX_DNS="1.1.1.1 8.8.8.8"` goes back to the defaults), the `box-profile` profile (port-isolated NICs — boxes can't
reach each other), and the host firewall: box's own nftables tables, which close
the host, private networks and the other boxes to a box, and a box to the host.

**No firewall, no boxes.** `box-firewall.service` loads those rules at every boot,
before Incus starts. A drop-in for `incus.service` loads them once more, and where
they do not load, Incus does not start, and so no box does. `box doctor` says so,
and one command puts it right and brings the boxes back:

```sh
sudo systemctl restart box-firewall
```

It can be run at any time, also to have a change in `firewall.d` read: the rules are
replaced in one step, and no connection is cut. A drop-in for `nftables.service` runs
it whenever that service starts, stops, restarts or reloads, as each of those removes
every rule on the host (Debian's `/etc/nftables.conf` begins with that). Another for
`docker.service` puts box's two rules into Docker's `DOCKER-USER` chain each time
Docker starts, and UFW gets its two rules once, from `setup-host`.

| After | What is missing | Run |
|---|---|---|
| nftables started, stopped, restarted or reloaded | Incus's NAT: boxes have no internet | `sudo systemctl restart incus` |
| Every rule removed by hand (`nft flush ruleset`, `nft -f /etc/nftables.conf`) | box's rules too: **boxes can reach the host and its networks, and those can reach them** | `sudo systemctl restart incus` |
| UFW installed or reset after `setup-host` | the boxes' DNS and internet | `box setup-host` |
| nftables rules of your own that drop what they do not know | the boxes' DNS and internet, and at the next boot their addresses | the lines below |
| firewalld | the same | `sudo firewall-cmd --permanent --zone=trusted --add-interface=boxnet && sudo firewall-cmd --reload` |

`box doctor` reports all five. A restart of Incus leaves the boxes running, but ends
the open sessions in them, granted users' too. Keep nftables rules of your own in a
file that you load by itself.

A packet has to pass every firewall of the host. So a chain of yours on `input` or
`forward` with `policy drop` needs these lines, above what drops
([#362](https://github.com/heavy-duty/box/issues/362)). They open nothing more than box's
own rules do. Granted users' boxes are on `boxnet` too, so there is nothing to add for them:

```
# in the chain on input
iifname "boxnet" accept
# in the chain on forward
iifname "boxnet" accept
oifname "boxnet" accept
```

`setup-host` installs `dnsmasq-base` too, which boxnet's DHCP and DNS need and
Debian cloud images skip as a Recommends (#280).

Exit status: `0` the host is ready (or you are in the restricted tier, for whom
it checks nothing and says so), any other status is a fault, `1` for most.
(`install.sh` exits `3` whenever the host setup it was asked for did not
finish, whatever the reason.)

The stack's subnet is `10.88.0.0/24` when free. setup-host **never builds on
a subnet something else already claims** — most tellingly when this machine's
own default gateway sits inside it, which means it is being run *inside a
box*: a nested `boxnet` on the guest's own uplink subnet captures its gateway
address and blackholes the guest's egress in intermittent,
maddening-to-attribute blackouts
([#80](https://github.com/heavy-duty/box/issues/80)). Instead of refusing, a
bare `box setup-host` decides for itself: an existing `boxnet` bridge is
converged on as-is (the bridge is the pin — it is never re-addressed), and a
claimed default triggers an auto-pick of the first free `/24` from
`10.89.0.0/24` through `10.127.0.0/24`, announced loudly — so drills and
rehearsals *inside a box* work with zero flags. `BOX_SUBNET=<a.b.c.0/24>`
pins the subnet explicitly for scripted hosts (the bridge's address;
the firewall needs none); a pin is honored or
refused, never silently overridden. `box doctor` recognizes the poisoned
state (a gateway held as a local address, duplicate uplink routes) on the
machine it runs on and inside every box it probes.

**Where the boxes live.** The storage pool carries every box's root device,
and by default it is one file on the root filesystem. `box setup-host` reserves
its whole size at once, so boxes can never fill the host: all that is free, less
10 % of the filesystem and at least 20 GiB, or `BOX_STORAGE_SIZE=200GiB`. `df`
then shows the host as nearly full; `box disk` shows what is really used.
`BOX_STORAGE_SOURCE=/dev/sdb box setup-host` places the pool on a disk of its
own (Incus formats and owns it outright — the recommended form), and
`BOX_STORAGE_SOURCE=/data/bulk/incus` places it on an already-mounted
filesystem ([#180](https://github.com/heavy-duty/box/issues/180)). The
value must be an absolute path and reaches Incus exactly as typed, so a
directory whose name contains a space or a `#` is placed — and reported —
as the path you named rather than as the part before it. The one shape it
refuses is a path containing a newline or a tab: the preseed carries the
source as a YAML scalar and YAML folds a line break inside one to a space, so
that value cannot be transmitted faithfully and is declined rather than
quietly changed.

This is a **fresh-host** setting: a pool is created once, and setting the
variable never moves one that exists. On a host that already has a pool
setup-host refuses when the variable disagrees with the live source — naming
both — and re-runs clean when it agrees; moving a pool that already carries
boxes means moving every box's root device, which is a migration rather than
a re-run. Agreement is judged against the source Incus was *handed*, not the
one it reports: on a block device it formats the disk and then records the new
filesystem's UUID as the pool's source, so `BOX_STORAGE_SOURCE=/dev/sdb`
re-runs clean rather than refusing at its own pool.

That recorded path is a string kept at creation, though, and a device *name*
is assigned in enumeration order — it can move to another disk across a
reboot, an added controller or a hot-plug, while the filesystem UUID cannot.
So a re-run naming a block device is checked against what that path holds
**now**: same disk, it re-runs clean; another disk, or a device this run
cannot read at all, it refuses and names the live UUID, the path the pool was
made from, and what that path holds instead. `lsblk -o NAME,UUID` finds the
disk that does hold it; unsetting `BOX_STORAGE_SOURCE` re-runs the script
against the host as it stands. Mounted-path sources are unaffected — Incus
keeps those verbatim, so the path itself is the current fact.

`box doctor` prints the pool's driver and its source — and, where those
differ, the path it was built from, with the same caveat about device names —
which is what answers "what is filling my root disk" without an Incus lesson.

## Multi-user hosts: the restricted tier

One host, several people, and not everyone should hold the daemon. Incus's
socket is all-or-nothing — `incus-admin` group members own every instance on
the machine — so box layers a second tier on
[incus-user](https://linuxcontainers.org/incus/docs/main/projects/):

| tier           | who                              | what they hold                                                    |
| -------------- | -------------------------------- | ----------------------------------------------------------------- |
| **admin**      | root, or the `incus-admin` group | everything: all boxes, the stack, `setup-host`, `grant`           |
| **restricted** | each user with a `box grant`     | their **own** boxes only, on the same hardened network            |
| none           | everyone else                    | no socket, nothing                                                |

An admin hands the tier out per user, and takes it back:

```sh
box grant dev1 --disk 200GiB   # dev1 can now: box new / list / shell / snapshot / rm — their boxes only
box revoke dev1             # tier removed; their boxes survive (grant again restores).
                            #   it counts at once, also in sessions they hold
box revoke dev1 --purge     # ...or delete everything they had, too
```

Incus gives its socket for users to the group `incus`. box gives it to each granted user
by name instead, since a program with the setgid bit keeps a group for ever (#354). So
the group `incus` opens nothing on a host with box: who is in it needs a `box grant`.

`grant` is an idempotent convergence, not a flag flip, because incus-user's
defaults miss box's contract four ways (see [the plan
doc](docs/plans/2026-07-18-restricted-tier.md)): it pins each user to a private
_unhardened_ NAT bridge, it blocks snapshots, it cannot see the `box-profile`
profile, and it lets each user attach every graphics card of the host. Granting
rewires all four: the user's project is restricted to `boxnet` **and only boxnet**
— the hardened network is not their default placement but the only one their
certificate can express — snapshots and backups are allowed (the clone and `box
export` workflows), graphics cards are blocked but for a project with one from
`box gpu` (#346), and the shipped profile is installed into their project. Re-run
`box grant <user>` after upgrading box to refresh the profile, like `setup-host`
for the stack.

**Services get the same tier** (#281). `box grant --service gig --disk 200GiB` grants a
no-login system account a daemon runs as: its project is fenced exactly like a
person's, plus managed disks only (`restricted.devices.disk=managed`, so a
service never mounts host paths into an instance) and the
`user.box.service=true` marker. The grant needs no home for the account, and
it refuses an `incus-admin` member, whom nothing could fence. The service
reaches its project through incus-user's socket (`unix.socket.user`) with
`project=user-<uid>`, which refuses it before the grant. This is how other tools
mint instances under box's contract without admin rights (heavy-duty/handbook
proposal 0011).

**A grant's disk** (#340). `box grant ann --disk 100GiB` is all that ann can have,
in boxes, extra disks, snapshots and images together. It counts in full at once,
so it is refused when the pool cannot promise it. The first grant needs `--disk`,
or a pool of its own.

**A grant's pool and caps** (#282, #283). `--pool NAME --pool-size SIZE`
gives the grant a btrfs loop pool of its own and confines the project to it,
so a full tenant pool fails that tenant and never `default`. `--memory`,
`--cpu` and `--instances` set the project's own `limits.*`, so a tenant can
never starve the host's other guests (`none` unsets one). Under a cap, Incus
refuses an instance that sets no `limits.cpu`/`limits.memory`: `box new`
always stamps both, and a tool's own profiles must set them too. When a
default would exceed a cap, `box new` refuses before minting and names the
sizes that fit; it never adjusts them for you. Revoking a service
(#285) refuses while a unit still runs as it (stop it first, so it drains),
purges every profile and custom volume with `--purge`, and keeps the pool
unless `--purge-pool`.

**A tool's instances can be boxes** (#284). A tool that mints through the
Incus API inside its grant marks its instances with a profile carrying
`user.box: "1"`, and box reads that key from the expanded config: `box list`,
`box info` (which says *minted outside box new*) and `box rm`, run as that
user, all see them. Setting it is a contract. The profile carries the
`boxnet` NIC exactly as `box-profile` does (copy its `eth0`), adds no other
NIC, and attaches no host-path disk. A service grant already refuses host
paths.

### Sharing boxes (#287)

One box per owner is the default. Two ways to share, and which to pick:

- **(a) incus-admin.** Put the staging users in `incus-admin` and they share
  the `default` project with every admin. It works today, and it costs the
  **full daemon socket**: `setup-host`, `teardown-host` and every project on
  the host are within their reach. Right only when they are admins anyway.
- **(b) A shared tenant (recommended).** A service grant that a host group
  operates:

  ```
  sudo groupadd staging; sudo usermod -aG staging alice
  sudo useradd --system --no-create-home --shell /usr/sbin/nologin stage
  box grant --service stage --share staging --disk 200GiB
  box --as stage new --name web      # alice, from her own shell
  ```

  `--share GROUP` writes a sudoers rule, validated by `visudo` before it
  lands, that lets GROUP run **box itself, and nothing else,** as the
  service. `box --as NAME …` re-runs the command that way and never prompts
  for a password. Someone outside the group is refused and told which group to
  join. The boxes live in the service's fenced project like any grant's
  (boxnet only, managed disks). `--unshare`, or `box revoke stage`, takes the
  rule away. Sharing needs box installed globally (`/usr/bin/box`).

  **Everyone in the group holds everything inside every box in the tenant:**
  agent logins, git credentials, SSH keys, shell history. The grant says so
  every time it shares.

Per-box co-ownership, with visibility, access and lifecycle as separate
rights, is planned in `docs/plans/multi-owner-boxes.md` and not built.

What a restricted user gets is the full contract: same firewall, same DNS
isolation, same pinned resolver, same port isolation, same box↔box drop —
and their boxes cannot reach another user's box, which is the same
box↔box drop doing its one job. `box expose` works for them too, and for the
members of a shared tenant. What they can't do stays honest: `box setup-host`
and `box doctor` answer at their tier instead of failing at it.

`drill/multiuser.sh` rehearses all of it live — two users, real grants, real
boxes, probes from inside — and CI runs it on every PR (container mode; the
VM boundary itself is proven on real hardware, like the rest of the drill).

## Quick start

```sh
box new --name work --size medium   # a blank box, nothing converged
box shell work                      # a root shell: box creates no users (#291)
```

**That box is blank, and blank is literal.** The seed carries a fixed 1GiB
`/tmp`, chrony, `curl` and `ca-certificates` — that list is the whole of it.
**No users** (#291): a fresh box holds root alone, so `box shell` and
`box exec` enter as root by default, and a tenant arrives with convergence.
No swap, no `python3-venv`, no `shellcheck`: those come from convergence too
(#290). There is no coding agent on it, and **no `gh`**. Authenticating is therefore not the first thing you
do on a fresh box. Converging is.

**Box mints; you converge.** Turning a box into a coding-agent box, a server,
or anything else is four steps, and box performs none of them
([#214](https://github.com/heavy-duty/box/issues/214)):

```sh
box new --name work --size medium        # a blank box, nothing converged
box root work                            # root inside it, authorized by the host's Incus socket
# then, inside the box, as root:
curl -fsSL https://raw.githubusercontent.com/heavy-duty/rig/<ref>/install.sh \
  | RIG_REPO=heavy-duty/rig RIG_REF=<ref> bash
rig bootstrap claude-box               # creates the role's tenant (claude) and converges
```

Once your converger has put a toolchain and a tenant on the box, enter as that
tenant and authenticate inside it — box never handles the credential, before or
after:

```sh
box shell --user claude work     # --user names who to enter as; it must exist
gh auth login                    # or drop a PAT in — your git credentials, your call
git clone https://github.com/you/project && cd project
```

**Read the cold-start promise honestly.** This is a four-step path whose convergence you wait through interactively, in a
shell you opened. What you get for it is a tool with one job — box provisions
and manages the VM, and the thing that converges it is yours to choose,
version and run.

Three details in that block are load-bearing:

- **`--size medium` is not decoration.** A role never implied a size, and
  omitting it gives you 2/2/20.
- **Root by default, `--user` by choice** (#291). `box shell`/`box exec`
  enter as root unless `--user NAME` names someone who exists in the box; a
  missing NAME is refused, listing who does exist, and never falls back to
  root. With exactly one regular user present, the root entry prints a hint
  naming them. `box root` is the explicit spelling of the default, authorized
  through the host's Incus socket rather than anything in the guest
  ([#176](https://github.com/heavy-duty/box/issues/176)).
- **`box root` is a login shell**, so `$HOME` is set and a converger that
  reads it needs no workaround.

## Sizes and seeds

The public mint shapes are:

| Mint shape | Meaning |
|---|---|
| `box new --name <box>` | The seed: root only, a fixed `/tmp`, chrony, curl — nobody home |
| `--size medium --autostart --require-vm` | A server (#288): VM-only, back after a host reboot |

**The seed is thin and it is the whole of what box installs.** It carries
`curl`, `ca-certificates` and `chrony`, and caps `/tmp` at a fixed 1GiB — and nothing that joins a tailnet or admits a credential. **An
unconverged box has no swap and no Python venv or shellcheck** (#290, #253
D6/D9): the rig-templates agent roles install `python3-venv` and `shellcheck`
(`APT_EXTRAS`) and lay swap (`SWAP_SIZE`), so a box you never converge
degrades under a memory spike straight to an OOM kill. That is the stated cost
of box not converging, not an oversight. `curl` and
`ca-certificates` are there for **your** installer, not box's: the first line
of the converge above is a `curl … | bash` inside the box, and a bare cloud
image is not guaranteed to ship either.

**A tenant is the converger's, and so is whether it holds sudo; the operator
enters as root from the host** ([#177](https://github.com/heavy-duty/box/issues/177),
[#291](https://github.com/heavy-duty/box/issues/291)). box creates no users,
so the role that creates the tenant decides its privilege — rig-templates'
agent roles create theirs with no sudoers entry, so `sudo` inside an agent box
fails — and `box root <box>` still lands as root, authorized by the host's
Incus socket rather than by anything in the guest
([#176](https://github.com/heavy-duty/box/issues/176)). Root was never what
contained a coding agent; the VM is. What it cost was the ability to add any
control *inside* a box later — an egress allowlist, a read-only mount, an
audit trail — each of which is one `sudo` away from being switched off while
the tenant holds it. The role ships the toolchain instead, and user-local
installs still work unprivileged — `python3 -m venv`, `cargo`, `uv`, and
`npm install --prefix <dir>` (a *global* `npm -g` writes to `/usr`, so point
it somewhere the tenant owns once: `npm config set prefix ~/.local`) — and
anything genuinely needing `apt` is one `box root` away. A staging box's
`ops` gets its passwordless sudo from rig-templates' `staging-box` role
(`USER_SUDO`), not from box.

**Anything that joins or admits stays yours, and now so does everything
else.** The `staging-box` tenant's tailnet workload join holds a pre-auth key
and was always operator-run ([#69](https://github.com/heavy-duty/box/issues/69)'s
split); since #214 the server posture beside it is too. Both run inside the
box, through `box root <name>`:

```sh
box root staging1
# then, inside the box, as root — after installing your converger as above:
rig bootstrap staging-box
rig bootstrap workload-server --hostname staging1
```

**Box reads no converger pin.** `RIG_REPO` and `RIG_REF` used to select which
revision box installed into every guest it minted
([#81](https://github.com/heavy-duty/box/issues/81),
[#150](https://github.com/heavy-duty/box/issues/150)). Box installs nothing
now, so it does not read them: exporting either changes nothing about what is
rendered or minted, and box says nothing about it — the variables belong to
the installer you run inside the box, which is where you pass them. A mint
makes no network request of its own for a pin, so minting works offline.

```sh
box new --name scratch           # the DEFAULT: bare Debian + the thin seed,
                                 #   same isolation, nobody home
```

A seed **cannot** name a network, a profile, or a `security.*` flag —
there is no key for them. Every box launches with the shared `box-profile`
profile (the isolated NIC + root disk), so every box gets the identical
trust boundary. `--size small|medium|large` selects a resource bundle (small
is the default), overridable at mint time — inline
(`--cpu 2 --memory 3GiB --disk 20GiB`) or via
`BOX_CPU` / `BOX_MEMORY` / `BOX_DISK` environment variables (the scripting
form). Resolution is `--cpu/--memory/--disk` > `BOX_*` environment >
`--size` > seed/default values:

| Size | CPU | Memory | Disk |
|---|---:|---:|---:|
| `small` | 2 | 2GiB | 20GiB |
| `medium` | 4 | 8GiB | 60GiB |
| `large` | 8 | 16GiB | 120GiB |

The default mint path defaults to `small`. Named sizes apply to fresh mints; `--from` clones keep the explicit
`--cpu`/`--memory`/`--disk` override surface.
The seed's generation (`seed/3`) is stamped onto the instance,
and a clone still knows it, because `incus copy` carries the metadata.
`box checkup <box>` reports it; a box with no marker, which `box new` did not
mint, says it is unknown rather than guessing from the guest's current contents.

## Log in once, reuse via snapshots

Because every fresh box is creds-free, re-authenticating each time would be
toil. Snapshot an authenticated box and clone from it instead:

```sh
box snapshot work authed   # checkpoint after you've logged in
box new --name feature --from work/authed   # clone the authed state into a new box
```

`--from` copies the whole box (agent login, git creds, clones and all) while
preserving isolation. You can also `box new --name x --from work` to clone
a box's live state, or roll a box back with `box restore work authed` — which
asks first, since a rollback discards everything since the snapshot (`--force`
skips the prompt, and scripts must pass it: with no terminal to ask on, box
refuses rather than assuming yes).

`box new --from` returns while the clone finishes its first boot, in which
cloud-init runs again to set it up under its own name. To wait for that:

```sh
box wait-ready feature --booted
```

A clone installs and updates nothing by itself, as its image has the packages, so
it is ready as fast without name lookups. Its package lists are as old as its
source's: run `apt update` in it before `apt install`.

Forgotten what you called a checkpoint? `box info work` prints the box's
snapshot labels and the `--from` line to clone one.

### `pristine` — the one checkpoint box takes for you

Every fresh mint marks a snapshot called `pristine`
([#104](https://github.com/heavy-duty/box/issues/104)) at the one moment it
is true: **after cloud-init, before anything converges the box.** At that
instant the guest is pristine Debian plus box's thin seed — root, chrony, the
`/tmp` cap — and nothing else. It exists for a few seconds on every
mint, so box captures it rather than asking you to be quick.

```sh
box restore work pristine   # undo the convergence and everything since
```

That is a complete undo for a convergence run: what one installs — docker,
node, an agent CLI, a context file, a role marker — is box-local and
file-shaped, so a filesystem rollback reaches all of it, without paying a
re-mint.

Three things it deliberately does not do:

- **It is an undo, not a backup.** Snapshots die with their box: `box rm`
  deletes a box _and_ every snapshot it has. `box export` is the only state
  that outlives the box — see below.
- **It cannot reach off-box state.** A tailnet join, a GitHub runner
  registration, a pushed commit: those are records held somewhere else, and
  no filesystem rollback undoes them.
- **A `--from` clone gets no `pristine` of its own.** It starts from a disk
  the source has used, so it has no pristine moment to capture, and
  box will not label a source's worked-in state as one. Cloning a _box_
  inherits the source's snapshots (a real `pristine` among them, if the
  source had one); cloning a _snapshot_ starts with none. `box new` says
  which of the two you got. A `box restore` to an inherited snapshot
  would bring back the network address and box id of the source, so it is refused
  while you have a box with that address. Clone it instead:
  `box new --name fresh --from feature/pristine`.

On a host whose storage pool uses the `dir` driver, a snapshot is a full
multi-GB copy rather than a near-free copy-on-write mark, so the mint
**skips** `pristine` and says so loudly — take it by hand with `box snapshot
<box> pristine` if you want it anyway. btrfs is what `box setup-host`
installs by default precisely so snapshots are cheap. `BOX_SNAPSHOT_PRISTINE=0`
skips the mark on any host.

## Survive the host: `box export` / `box import`

Snapshots live _inside_ a box, and `box rm` deletes the box **and** its
snapshots. `box new --from` clones — but the clone still lives on the same
host, under the same stack. `box export` is the way out
([#70](https://github.com/heavy-duty/box/issues/70)): one portable file that
outlives the box, the host stack, and the machine.

```sh
box down work                        # export wants a settled disk
box export work                      # → work-<UTC stamp>.tar.gz, snapshots included
box rm work                          # nothing is lost anymore
# ...rebuild the host / carry the file to another machine...
box import work-<stamp>.tar.gz       # the box is back — snapshots, logins and all
box import work-<stamp>.tar.gz --name work2   # or under a new name
```

This flow survives `box rm`, a host rebuild, and a move to another machine; it
does not promise migration across box releases. Everything `incus import`
restores is the artifact's truth (disk, config, snapshots); what box re-stamps
on import is _this_ host's truth — the `user.box=1` boundary tag, the
`box-profile` placement when every profile named by the artifact already exists
on this host, and a fresh machine identity, the same move a clone gets. The
host socket of `box socket` stays behind, and import names it. If the
artifact names a profile this host lacks, Incus refuses it before box is
consulted. An imported box can therefore never collide with the box it was
exported from. A snapshot that came with it still has the old address, and
`box restore` refuses it while another of your boxes has that. A granted user does not
see the boxes of others: there Incus refuses the start while the other runs, and box
says why. Import also
refuses a name any existing instance already holds.
`--instance-only` exports the live state without the snapshots.

While Incus exports or copies a box, `box rm`, `box snapshot rm` and `box rename` refuse:
both at once would lose snapshots. Incus goes on for some seconds after a `box export`
that was cut off
([#361](https://github.com/heavy-duty/box/issues/361)).

`box export` ends when the file is on the disk, so `box rm` may follow at once. An import
needs room for the size of the box and for what its snapshots hold, at least twice the
size. Each snapshot comes back as a full copy, where before they shared most of their
data: on a pool that is nearly full, look at `box disk` before `box rm`
([#360](https://github.com/heavy-duty/box/issues/360)).

An export is written in a folder `<file>.part.XXXXXXXX` beside the file and takes its
name only when it is whole, so `--force` needs room for the old file and the new one. A
box that `box import` or `box new` did not finish, because it was killed say, is marked:
`box list` names it, it does not start with the host, `box start` refuses it, and
`box rm` removes it ([#349](https://github.com/heavy-duty/box/issues/349)).

**What an import trusts.** Before the first start, box checks what the file
configures on the host's side, in the box and in each of its snapshots. Only
what box writes itself and what Incus stamps may be there. A shared host folder,
a `raw.lxc` key, a second network card or a snapshot with a profile that is not
`box-profile` is refused by name, and the import is removed again. The box itself
is put on `box-profile`, whatever profile the file names. A file that sets no limit
for CPU or memory gets the one of `box new`, and box says so. One that holds a
container needs `--container`, as with `box new`. A file made with
`incus export --optimized-storage`, one that gives its disk no size and one whose VM
disk is larger than it says are refused. There is no override:
take it off your own box before `box export`, and add it again after the import. What is
_inside_ the box stays its maker's: programs, users, keys and whatever runs at
boot. Import a stranger's file as you would run their program in a box, and give
it no logins.

**The file is a credential.** A box's disk carries everything inside it —
agent logins, git PATs, SSH keys, shell history. Export scrubs nothing (a
"scrubbed" disk image would be a lie) and shouts instead, every time. Store
and move the file like the secret it is.

## Who uses how much disk: `box disk`

```
box disk                                # per pool, box and extra disk; --json: for programs
box disk give work data --size 100GiB   # an extra disk for work; --pool: on which pool
box disk give lab data --restart        # now for lab, with its data
box disk take data --restart            # nobody has it
box disk rm data                        # delete it; asks first
```

Every box, extra disk and grant has a maximum, containers too, and all of them
count in full. **A box, clone, import, snapshot, disk or grant that could take a
pool past what it has is refused**, and nothing is made. 5 % of a pool stays free
(at least 1 GiB), and 10 % of the host (at least 20 GiB). Incus holds the same
limit, so two commands at once cannot get past it, nor what you make with plain
`incus` (but see the limits below). Give that a size: Incus refuses one without.

From 85 % used on, box warns after each command that makes or starts something, and
in `box disk` and `box doctor`.

An extra disk is for one box at a time, a container's at `/mnt/<disk>`, a VM's as an
empty disk that you format (`box help disk` has its path):

| Command | An extra disk |
|---|---|
| `box disk give` | goes into a running box at once; from a box that runs only with `--restart` |
| `box disk take` | needs its box stopped, or `--restart`; the data stays |
| `box snapshot`, `box new --from` | is not in it, and box says so |
| `box restore` | refused when the box has other disks now than in the snapshot |
| `box export` | refused until `box disk take` |
| `box rm` | stays with its data, and box names it |
| `box rename`, `down`, `start`, `restart` | stays with the box |
| `box teardown-host` | stays with its data, and box names it |
| `box revoke --purge`, `box uninstall --everything` | is deleted, and named before |

**Known limits.** A container that has filled its own size may not start again;
box then says how to make it larger. After several snapshots were deleted or
restored btrfs can lose count, and then a container can write more than its size
until it is counted anew. Meanwhile box counts too much rather than too little, and
may refuse what would fit. It says so, with the command. The nightly update has it
count anew, unless you turned that off. VMs are not affected, and a reserved pool
still cannot fill the host.

Two things are not held to a size, and can fill the pool, but not the host: a file
that a granted user takes in with plain `incus import`, whose disk can be larger than
it says, and btrfs subvolumes that root in a container box makes. box counts what they
really use, so such a user gets nothing more from box, and names a disk that is over
its maximum. For users you do not trust that far, give the grant a pool of its own
(`box grant --pool`): then only that one can fill up.

## See a dev server: `box expose`

The isolation contract says no inbound path exists — which is one "no" too
many when you're coding in a box and want its dev server in your browser.
`box expose` opens a private door to one port of a box:

```sh
box expose work 3000         # stays in the foreground; Ctrl-C closes the door
```

It listens on a unix socket on the host that only you can use, and prints the
line for your own computer, where you then open http://127.0.0.1:3000:

```sh
ssh -L 3000:/run/user/1000/box/work-3000.sock you@host
```

Both in one command, from your computer:

```sh
ssh -t -L 3000:/run/user/1000/box/work-3000.sock you@host box expose work 3000
```

Whoever may run commands in the box may open a door to it, with no admin: a
[restricted user](#multi-user-hosts-the-restricted-tier) to their own boxes, and a
member of a shared tenant with `box --as <tenant> expose …`, where the socket
is the member's and not the group's. Each connection goes through one
`incus exec` to `127.0.0.1` in the box, or `::1`, so the server needs to listen
nowhere else. The firewall and the box's config stay as they are, and
when the command ends, by Ctrl-C or with your ssh session, nothing is left on
the host or in the box.

- **`--tcp <host-port>`** listens on the host's `127.0.0.1` instead: for a
  browser on the host itself, or where the host's sshd has
  `AllowStreamLocalForwarding` off. Every user of the host can then reach the
  server, and box says so.
- **Without a login session**, as after `sudo -u` or for a service account, the
  socket is in a new directory in `/tmp` each time, still yours alone. A door
  opened with `sudo box` is root's, so `ssh -L` as yourself cannot use it.
- **A new connection costs one `incus exec`**, a fraction of a second. That is
  fine for a dev server, whose connections stay open, and slow for one that
  needs a connection for each file. Four start at once and the others wait their
  turn: Incus gives up on a VM's agent after five seconds, and a busy one lost
  connections when many came together.

## Give a box a graphics card: `box gpu`

**Experimental:** not yet tried with a real card, and its form may change (#344). On a
host where nobody uses it, nothing is different.

For an NVIDIA card in the host and a VM box (`--vm`), by whoever can use `sudo` there:

```sh
box gpu                          # the cards, and who has them
box gpu give work                # the host's card for work
box gpu give lab --restart       # now for lab: stops both boxes, starts them again
box gpu take --restart           # back to the host
```

A host with more than one card takes its address, as listed: `box gpu give work
08:00.0`. One box has one card, and one card is in one box.

**Boxes of granted users.** A name alone is a box of your own `box list`. A granted
user's is named with its project: `box gpu give user-1001/work`. That user starts,
stops and restarts the box with the card; without `sudo` they can neither move the
card nor take it back. Their `box start` cannot see whether another user's box runs
with the same card.

`box grant` closes the host's cards for its user, and `give` opens them for the
one project that gets a card. Incus knows only all of the host's cards or none. So
**as long as a box of a user has a card, that user can attach every other graphics
card of the host**, to a container too, copy the device to other boxes of theirs,
or take it off. A second card that must stay out of their reach means: give the
first to nobody but an admin's box. What they do beside a `give` or `take` is
seen: those fail as long as anything of theirs holds a card that box did not give,
and name it.

A snapshot from that time still names the card. When the card has gone elsewhere,
`box restore` refuses it, and so does Incus for a granted user. `box new --from
work/label` makes a box of such a snapshot without the card.

**With `--remote` box does not look for cards.** Start, restore, clone and remove a box
that has one on its own host.

**The card stays the box's until `take`**, while the box is down and over a
restart of the box or the host. In that time the host cannot use it. Its record is
`/etc/box/gpus`, and `box-gpu.service` keeps the card from the host's driver at
each boot, before that loads. Plain Incus gives the card to the host's driver at
each stop of the box and takes it away, in use or not, at the next start. A driver
in use does not let go, and then the host hangs. So `box start` refuses a box whose
card is not kept, and `box gpu give` puts that right. **`incus start` and Incus's
own start at boot do not ask box**: should `box-gpu.service` have failed, look at
`box doctor` before you start a box with a card that way.

**The host has to stop using its driver first.** All NVIDIA cards of a host share
it, so this holds for the others too: they lose the driver for a moment. `give`
names the programs that use it and changes nothing. The card's sound output counts
too, at `give` and at each start of the box: Incus takes it from the host's driver
there, and that waits for its last user without end. A sound server of a desktop is
such a user. Between `box restart` and the start behind it, and at a restart from
inside the box, nothing looks: do not run one on that host while a box has the card.

**The card is the host's only one.** Then `give` ends the host's screen, and it
stays dark until `take`, also after a restart of the host. After `take` a desktop has
its screen again. **The text console may not**: it comes back only with a driver that
draws one, NVIDIA's from version 570 on. Debian 13's 550 does not, and there it stays
dark until the host restarts. A desktop is ended by you, with all its programs, so
work over SSH from another machine:

```sh
sudo systemctl stop display-manager
box gpu give work
# ... and to have the desktop back:
box gpu take --restart
sudo systemctl start display-manager
```

Without SSH the keyboard still works, in the dark: Ctrl+Alt+F2, your name, your
password, `box gpu take --restart`, your password again for `sudo`, and then
`sudo reboot`.

**What the host needs:** VT-d or AMD-Vi/IOMMU on in the BIOS, and a slot whose
IOMMU group holds nothing but the card; `give` says if not. **What the box needs:**
the driver. box prints the line and installs nothing. On Debian, with `non-free` in
its sources, then a restart of the box:

```sh
apt install linux-headers-amd64 nvidia-driver
```

A box with a card takes all its memory at the start.

**What the other commands do with it:**

| Command | With a card |
|---|---|
| `box new --from` | the clone never has it, from a snapshot of that time too |
| `box restore` | stop the box first; refused where the snapshot has not the same card as the box now. Snapshot without the card: `box gpu take`, restore, give it again. Snapshot with a card that the box does not have: `box new --name <new> --from <box>/<label>` |
| `box rm` | stop the box first, also with `--force`; then the card is with nobody until `give` or `take` |
| `box down --force` | does what you say, but a card cut off like that may not work until the host restarts |
| `box export` | refused, for snapshots of that time too, as an import takes no such file |
| `box info` | shows the card's address |
| `box teardown-host`, `box uninstall`, also with `--everything` | refused until `box gpu take` |
| `box revoke --purge` | refused as long as a box of that user has a card |

**After an interruption** (a power cut, ^C) no two boxes have the card. `box gpu`
says where it is, and `give` or `take` goes on from there.

**A card you gave a box by hand** (`incus config device add ...`), or that a profile
gives it, is listed as that, and box leaves it alone. `give` and `take` print the
command that takes it off; after that, give it with box.

**What it costs in isolation.** The box controls that hardware. The IOMMU keeps it
out of the host's memory, but what a box leaves in the card's memory or firmware,
the next one that has the card may find. A card is as trusted as the boxes that had
it.

## Commands

```
box new --name <box> [--size small|medium|large] [--autostart] [--require-vm] [--from <src>[/<snap>]] [--cpu <n>] [--memory <size>] [--disk <size>] [--vm|--container]
box list                     # list your boxes
box info <box>               # one box: state, IP, provenance, snapshots
box shell [--user <u>] <box> # root by default; --user enters as one who exists
box root <box>               # enter as root through the host's Incus authorization
box exec [--user <u>] <box> -- <cmd...>   # run a command in the box (root by default)
box cp [--user <u>] <src> <dst>           # copy files host ↔ box, scp-style (<box>:<path>)
box snapshot <box> [label]   # checkpoint (label defaults to manual-<epoch>)
box snapshot rm <box> <label> [--force]   # delete one checkpoint
box disk [--json]            # who uses how much disk, and what is left
box disk give <box> <disk> [--size <size>] [--pool <pool>] [--restart]
                             # an extra disk: a new one, or one that is there
box disk take <disk> [--restart] | rm <disk> [--force]
                             # from its box, data kept | delete it and its data
box restore <box> <snap> [--force] [--no-wait]
                             # roll back to a snapshot — destructive, asks first
                             # 'pristine' is auto-marked at mint: back to
                             # pristine Debian + box's seed, before anything
                             # converged it
box export <box> [<file>] [--instance-only]
                             # one portable file (snapshots incl.) — survives rm & host
box import <file> [--name <box>] [--container]
                             # mint a box back from an exported file, re-stamped
box rename <box> <new>       # rename a box (stop it first)
box down <box>|all [--force]
                             # stop (state kept; `start` resumes) — `--force`
                             # pulls the plug on a guest that will not stop
box start <box>|all [--no-wait]
                             # start a stopped box; returns when 'box exec' works
box restart <box>|all [--no-wait]
                             # restart — one incus call, not down-then-start; waits too
box rm <box> [--force]       # delete the box + its snapshots (asks first)
box expose <box> <port> [--tcp <host-port>]
                             # see a dev server: a private door, open until Ctrl-C
box socket <box> <host-socket>:<path-in-box> | --remove
                             # let a container box reach one unix socket of the host
box gpu [give <box> [<card>] | take [<card>]] [--restart [--no-wait]]
                             # experimental: an NVIDIA card for a VM box, and back; alone: the list
box incus <box> -- <args...> # escape hatch: any incus command, box resolved
box wait-ready <box>         # wait until 'box exec' works; --booted: until it has started
box checkup <box>            # is this guest fit for work? read-only fitness report
box doctor [--fix|--pin-dns] # is this host fit to mint boxes? diagnose from ground truth
box setup-host               # one-time host setup: Incus, the boxnet stack, the firewall
box updates [on|off|now]     # this host's nightly updates of Incus: look, switch, install at once
box grant [--service] [--disk <size>] <user>
                             # admin: a user's own boxes, and only those (see Multi-user hosts)
box revoke <user> [--purge]  # admin: take that back; --purge deletes their boxes too
box teardown-host            # remove the boxes and the host stack, not Incus and not box
sudo box uninstall --everything     # the host as it was before box, Incus included (see Uninstall)
box help [<command>]         # full help, or one command's page
```

Every command takes `--help`, and options come after the command
(`box list --json`). Exit status: `0` ok, `1` it went wrong, `2` you asked
wrong. Other codes may be added, so take every code but `0` as failed.
`box wait-ready` adds `3`, not ready in time, and `4`, stopped or failed
for 30 seconds, and so do `box start`, `restart` and `restore`, which wait up to 300
seconds for a box that they started (`--no-wait`: not at all); `install.sh` uses `3` where box is installed and the host setup failed;
`uninstall --everything` uses `3` for something in Incus that box did not make.
`box exec`, `box shell` and `box checkup` give the command's own status, or `119` when Incus stopped
or restarted meanwhile: then nobody knows how the command ended, and it may still be
running in the box. A command that ends in the same moment gives `119` too. Not seen
is an admin who ends the session with `incus operation delete` or
`incus admin shutdown`: that still reads as `0`.

The three lifecycle verbs also take `all` where a box name goes — `box
restart all`, `box start all`, `box down all`. `all` means exactly the boxes
`box list` prints for you, so it respects the tier boundary already in force:
an admin's `all` never reaches a restricted user's boxes, and a restricted
user's never reaches anything but their own. Each box is reported on its own
line, one failing box does not stop the others, and the exit status is
non-zero if any of them failed; with no boxes it succeeds and says so. The
fleet forms do not prompt — they are reversible acts on your own boxes — and
`rm` deliberately has no `all` form. Because the word is taken, `all` is not
a legal box name: `box new --name all` is refused, and so are `box import
--name all` and `box rename <box> all` — every door that would leave a box
carrying the word.

A fleet is usually mixed, so a box already in the state you asked for counts
as a success: `box down all` reports the ones that were already down and
`box restart all` starts a stopped box instead of erroring on it. `box start <box>` of
one that runs is a success too. That keeps
the exit status meaningful — non-zero means something went wrong, not that a
box had nothing to do.

A guest that stops answering the graceful stop hangs there, so `box down`
takes `--force` — `incus stop --force`, the power button. **Anything the
guest had not flushed to disk is lost**; the box itself, its disk and its
snapshots survive, and `box start` brings it back. It never happens on its
own: there is no timeout after which a graceful stop escalates, because a
`down` that is slow because the guest is flushing a large write is doing what
you asked. The boundary holds under it exactly as without it — box only acts
on an instance it tagged, so forcing skips the politeness, never the check.
`box down all --force` forces the fleet; the boxes already stopped are still
reported as the successes they are, untouched.

`new` fresh-launches a small blank box by default, or with `--from` clones an
existing box or snapshot.
A box is a VM. On a host without `/dev/kvm` it is refused, unless you say
`--container`: that isolates less (`security.nesting=true`), and is for tests.

## What minted this box: `box info`

A box outlives the image build it came from, and nothing else would record it
([#103](https://github.com/heavy-duty/box/issues/103)). There is no host-side
per-box store; the Incus instance config _is_ the database, so a fact not written at mint time is simply gone. `box new` now
stamps what it knew, and `box info` reads it back:

```
NAME       work
ID         3f2504e0-4f89-41d3-9a0c-0305e82c3301
STATE      RUNNING
TYPE       VM
IPV4       10.x.x.x

MINTED     2026-07-19T14:22:07Z by box 0.12.0
IMAGE      images:debian/13/cloud @ 8a2f1c9d4e5b…
MODE       vm (asked: auto)
ORIGIN     mint
```

The image line carries both halves on purpose: the seed names an
_unpinned alias on a moving remote_, so what it resolved to at that mint is the
only reproducible fact. `box info --json` carries every key verbatim — they
ride `incus list --format json` in `config`.

**`ID` is which box this is; `NAME` only looks like it**
([#181](https://github.com/heavy-duty/box/issues/181)). `box rename` is a
passthrough Incus is right to accept — same instance, every key riding along —
but to a script, a log or a note that kept the name, a rename is
indistinguishable from an `rm` and a fresh mint. Names are not unique either:
two restricted users each hold their own `work` in their own `user-<uid>`
project, and an admin a third. So `box new` stamps `user.box.id`, a kernel v4
UUID drawn on the **host**, and the name becomes an alias — the container
id + name shape, or Kubernetes' `uid` + `metadata.name`.

Host-side is the whole design, and the guest's `/etc/machine-id` is the
tempting answer that fails four ways: it is unreadable while the box is
**stopped** (the boxes an inventory most cares about), it does not exist until
systemd's first boot, the agents inside the box can rewrite it, and it
duplicates on exactly the operations box already guards — snapshot, export,
import, clone. Instance config is readable while stopped, invisible and
unwritable from inside the box, and re-stampable with one `incus config set`.
There is deliberately **no map file**: Incus config _is_ the map, and a
name↔id file on disk would be a second source of truth with no writer for the
paths that bypass box.

**Anything that mints, re-stamps.** A fresh mint, a `--from` clone and an
import each draw their own id — for a clone, inheriting it would be the bug,
since it would claim to _be_ its source — while a snapshot and a restore leave
it alone, because a restore is the same box. `box list` never shows it (that
table is for humans; the id is for machines), and the id **authorises
nothing**: `user.box=1` stays the ownership boundary.

**A clone re-stamps.** `incus copy` preserves `user.*` keys, so a clone inherits
its source's image and seed for free — but inheriting the mint stamp would
not make it stale, it would make it **false**: the clone was not present at that
mint. `box new --from` therefore re-stamps the four keys that describe _this_
instance's coming into being (`ORIGIN clone of work/authed`, a fresh time, the
box version that cloned it) and leaves the lineage keys alone, because the
clone's disk genuinely did come from that image and seed. `origin.from`
records one hop: a clone of a clone names its parent, not its grandparent.

**An import records the trip, and rewrites nothing but the id**
([#131](https://github.com/heavy-duty/box/issues/131)). Everything `incus
import` restores is the _artifact's_ truth, so an imported box keeps its mint
stamp verbatim — the mint time, the box version, the image and the origin
belong to the originating host and survive the trip on purpose. What `box
import` adds is the one fact the artifact cannot carry: that the trip happened.

```
MINTED     2026-06-01T10:00:00Z by box 0.12.0
IMPORTED   2026-07-20T09:14:03Z by box 0.12.0 (the mint above predates it)
ORIGIN     clone of work/authed
```

It is **not** `origin=import`, and the difference is the whole point. `origin`
answers how the instance came into _being_ — mint or clone — and overwriting it
would destroy that: the clone above would come back claiming to be an import,
with nothing left saying it was ever a clone and an `origin.from` naming a
lineage no key explains. The import is a _third_ fact, orthogonal to the first
two, so it takes its own keys and leaves every other one alone.

The `ID` is the one exception, and it is not really one: an id is not a fact
about the artifact but about a box on a host, and the box this artifact came
from may still be running — quite possibly on _this_ host, which is what the
MAC regeneration on the same path already exists to survive. Importing is
minting, so the id is re-minted; the old one is not kept, because lineage is
[#131](https://github.com/heavy-duty/box/issues/131)'s question and this key
owes only the identity itself.

The `IMPORTED` line sits directly under `MINTED` because that adjacency is what
stops the mint time being misread as this host's. Note what it does not claim:
box has no record of _which_ host minted the box, and a box can be exported and
re-imported onto the same host during a rebuild, so the line
states only the ordering — the one thing box actually knows.

**A box can make the trip more than once**, and both ends are kept: the first
import is pinned forever, the latest is refreshed on every arrival, and a count
says how many. Last-wins alone would erase the evidence of the earlier trips,
which is the same mistake `origin=import` makes one level up. (The shape
follows [heavy-duty/rig#61](https://github.com/heavy-duty/rig/issues/61)'s
manifest: a birth pair plus a latest pair.)

**A box that `box new` did not mint has no stamp** — a tool made it through the
API, inside its grant (#284) — and `box info` says so. `user.box.schema` names
the stamp's _shape_ (an integer, not the box version) so a box minted by a later release reads back on an older
box as "here is what I understand, and there is more I don't".

## Boxes are just Incus instances

A box is an ordinary Incus instance tagged `user.box=1`. box wraps the box lifecycle and
the isolation model — not all of Incus. It owns a command
when it must enforce something Incus can't see: that tag (it will not stop,
rename or delete an instance it didn't mint), the isolation stack, or the
creds-free snapshot workflow. For everything else, there's the door:

```sh
box incus work -- config show        # instance name appended
box incus work -- file push x.tar {}/tmp/   # or placed with {}
```

The box is resolved and tag-checked; the rest is passed to `incus` verbatim, and
the command is echoed before it runs. If it can move the box off the isolation
stack (profile, network, device, `security.*`), box warns and proceeds —
the trust boundary is then yours to keep. See
[docs/box-design.md](docs/box-design.md) for the rule and why the
command surface is a table.

## Isolation

The contract: **a box reaches the public internet and nothing else.** Not the
host, not your LAN, not another box, not even another box's _name_. What
enforces it, layer by layer:

- **Dedicated NAT bridge** `boxnet`, IPv6 off, and the host firewall drops
  whatever IPv6 a box sends all the same.
- **Host firewall: private space** — drops what boxes send to RFC1918, CGNAT and
  link-local addresses, and every new connection into a box, from a network or from
  the host itself.
- **Sibling isolation, at L2** — two boxes on one bridge are _switched_,
  never routed, so no L3 rule can separate them (learned the hard way; see
  below). `security.port_isolation` on every box NIC plus an nft
  bridge-family drop mean box A cannot exchange frames with box B at all.
- **No name-level reconnaissance** — the gateway's DNS server tells no box the
  name or address of another: Incus makes no names for it (`dns.mode=none`), and
  it takes none from DHCP requests (`dhcp-ignore-names`). The bridge's resolver is
  pinned to public upstreams (`no-resolv`), so tailnet names and split-DNS zones
  from a host-level VPN don't resolve inside a box either, nor does what stands in
  the host's `/etc/hosts` (`no-hosts`).
- **Host firewall: the host** — instance → host is dropped except DNS/DHCP at the
  gateway, including the host's public IPs. Entry is `incus exec` over the local socket only —
  **no inbound path exists**. `box expose` makes none: it goes in the same way,
  over `incus exec`, for whoever may run commands in the box anyway. What a box can reach
  on the host is the ports you list in `firewall.d`, vsock for a VM,
  and for a container the one unix socket you give it: both are described below.

**What holds, and what does not.** The host firewall is one layer: nftables' tables
`inet box` and `bridge box`, and nothing stands behind them but the port isolation
between boxes.

- Incus starts no box unless they load: at a boot, at an update, with a broken file.
- They come back by themselves after `nftables.service`, UFW and Docker did theirs.
- Root on the host can remove them, by `nft flush ruleset` or `nft delete table inet
  box`. Nothing notices, and the boxes that run reach the host and its networks until
  `sudo systemctl restart box-firewall`. `box doctor` compares the live rules with
  what box would load, and names the difference.
- Another program's rules can close more, never open more: a packet that box drops is
  dropped, whatever UFW or Docker accept.

The VM is the trust boundary: whatever runs inside — the coding agent, or
anything a template ships — can run arbitrary code and touch nothing you care
about.

### Opening a port to the gateway: `/etc/box/firewall.d` (#279)

Boxes reach nothing on the host but DNS and DHCP at the gateway. A tool that runs a service
boxes must call at bootstrap (a CI manager's callback, a pull-through mirror)
opens it with a drop-in, one file per tool:

```
# /etc/box/firewall.d/gig.conf
tcp 9997
```

Each non-comment line is `tcp PORT` or `udp PORT` (1–65535). Each port is
accepted **from boxnet to the gateway address only**, before the final drop, so
the host's other addresses on that port stay closed, and so does every other
gateway port. UFW lets everything from boxnet through to box's rules, so there is
nothing to add there, and a `ufw allow` of your own opens nothing to boxes. A
malformed line
is reported as `file:line` and **its whole file is skipped** (fail closed). The
other files still apply. To apply an edit: `sudo systemctl restart
box-firewall`. The files are re-read at every boot and every `setup-host` too.
`box doctor` lists the active ports, and `teardown-host` leaves the directory
alone, because the files belong to the tools that wrote them. To check that the
installed firewall reads drop-ins: `box-firewall --supports dropins` (exit 0).

### From a VM to a program on the host: vsock (#309)

A VM box can connect to the host over vsock (`AF_VSOCK`), which is not a
network: no address, no route, no DNS. The host is CID 2, and a program there
listens on a port of its own choosing. box does not set this up and does not
stop it.

- **The box's network rules do not apply to it.** Every program on the host
  that listens on vsock can be reached by every VM on the host. Incus listens
  there itself, for its guest agent. So a listener is open to all of them, and
  has to decide for each connection whether it wants that caller.
- **The caller is known by its CID**, a number the host's kernel gives, not
  the guest. `box info <box> --json` has it in `config`, as
  `volatile.vsock_id`, and `user.box.id` beside it. Take the caller from
  there, never from what it says, and refuse a CID that is no running box's.
- **Look it up for each connection.** Incus draws the number at the first
  start and keeps it over restarts, and a clone gets one of its own. But a
  stopped box does not hold its number: if another VM has it when the box
  starts, Incus draws a new one.
- **VM boxes only.** A container has no CID of its own. But a program in one may
  reach such a listener too: vsock in Debian 13's kernel (6.12) knows no network
  namespaces, so with the `vsock_loopback` module loaded a container connects as
  any program on the host does, with CID 1. That is no box's, and one more
  reason to refuse a CID you cannot look up.

What box promises is the field in `box info --json`, and that the host
firewall is the same whether or not anything listens on vsock.

### From a container to a program on the host: `box socket` (#309)

A container box can be given one unix socket of the host, at a fixed path in the
box:

```sh
box socket work /run/crew/work.sock:/srv/crew.sock
box socket work --remove
```

- **The host path says which box it is.** Let your program make one socket for
  each box, and give it to that box only:
  a path that another box has is refused. Every connection from it is that box,
  and any program in it: they can all connect. Do not go by the peer's user or
  process ID: those are of Incus's relay, which runs as the owner of the socket.
- **What the box sends is untrusted input.** Limit its size, the time you wait
  for it, and how many connections you keep open. The relay of today's Incus
  holds 4096 at once, which takes about 180 MB of the host's memory, and closes
  the ones above that. It passes bytes; do not count on file descriptors.
- **Nothing else opens.** The box reaches that one path of the host. What it does
  to the socket's path in the box, such as a symlink, changes only what its own
  programs find there. The host firewall stays as it is.
- **End a request with its length or a newline**, not by closing the sending side
  of the connection: the relay then closes both sides, and the answer is lost.
- **Your program may come and go.** The box starts without it, and while it is
  away a connection is closed at once, so the box has to try again. The same
  happens when more connections wait than your program's `listen` backlog holds.
- **It works across restarts**, so the path in the box is not below `/run` or
  `/tmp`: a box mounts those anew at each start, and often after the socket is
  there. A box that puts a directory in the socket's place does not start until
  `box socket <box> --remove`.
- **Containers only**, host administrators only, one for each box. `box info`
  shows it, and `box info --json` has it in `devices`, as `host-socket`.

| | the socket |
|---|---|
| `box restart`, `box down` and `start` | stays |
| `box rename` | stays, with the same host path: a path with the old name in it still means this box |
| `box new --from` a box or a snapshot | is not taken along |
| `box export` and `import` | the file names it, the imported box does not have it |
| `box restore` | is as it was at the snapshot. A snapshot with a socket that the box does not have now is refused, because it may be the socket of the box it was cloned or imported from |

`box incus` and Incus itself check none of this: `incus copy` takes the socket
along, and then two boxes speak as one.

### Measured, not claimed

Every clause above is probed live by an end-to-end drill, because the one time
this contract was reasoned about instead of measured, the reasoning was wrong:
box→box traffic was "covered" by an L3 drop that L2-switched frames never
meet — a hole found by probing, not by reading the rules. On a bare host the
drill installs the whole stack, mints the seed cold (#288), snapshots and
clones, probes every boundary from inside the boxes, opens and shuts a
door of `box expose` (and checks that the contract does not change), and removes what it
minted — currently **99 checks, 79 passing** in the last record (0.11.0-rc1's, of the 89 it had; #278 then added three `box cp` probes, #311 two on what a clone is, #317 one on the Incus version and one on boxes made at once, #320 one on a clone without name lookups, #309 two on the ways to a program on the host, #334 two on export and import, #324 two on `box expose`, #330 and #327 two on the host firewall, #329 took out six on flags that are gone, and #300 fixed the clock probes that blinded the rest of the guest-interiors phase). [drill/RUNS.md](drill/RUNS.md) is the full
history, including every trap that fooled a run into a wrong verdict.

### Run the drill yourself

The drill ships in the repo, not the installed tree — run it from a checkout.
Two versions used to be in play, the harness and the tree it fetched from
GitHub; now there is one: **the checkout you run it from is the code under
test** (#225). The drill installs that tree through its own `install.sh`, and
before issuing any verdict it asserts that what landed is byte-for-byte what
the checkout holds — so a stale checkout can only judge itself.

```sh
git clone https://github.com/heavy-duty/box && cd box   # or refresh an existing
git log --oneline -1                                    #   checkout — this commit is
                                                        #   the drill that will judge
bash drill/doctor.sh    # read-only: is this host healthy and the stack live?
bash drill/drill.sh     # FULL end-to-end — mutates the host; use a machine you own
bash drill/wipe.sh      # scorched earth: strip box's whole stack and
                        #   (--purge-storage) the pool and its images, so a run
                        #   starts from bare
```

To drill something other than latest `main` — a release ref, or a PR branch
on a fork — **check it out and run the drill there**. The drill installs the
tree it runs from and takes no ref (#225):

```sh
git checkout <branch-or-tag>                       # a release candidate
git clone https://github.com/<fork-owner>/box && cd box && git checkout <branch>
bash drill/drill.sh                                #   a PR under review, from its fork
```

The record's repository field is this checkout's `origin`, so drilling a fork's
branch from a clone **of the fork** records the fork — which is the point of
the field. Fetching that branch into a `heavy-duty/box` clone drills the right
commit and records the wrong repository, because `origin` is still upstream.

The doctor reads ground truth, not config claims — the kernel's `isolated on`
flag per bridge port, the process table, the resolver actually in use — and
diagnoses the host faults that have actually happened: a wedged Incus daemon,
a dnsmasq that silently isn't serving, a VPN resolver that boxes would
inherit.

`box doctor` answers whether the **host** is fit to mint and isolate boxes.
`box checkup <box>` answers whether one **guest** is fit to do its work. It
enters the named guest as root through the host's existing Incus authorization
and only reads: seed generation, numeric disk and memory headroom, `/tmp`, VM
swap or a container's host-managed swap policy, and kernel OOM history. It
never remounts, provisions, deletes, writes a file or changes configuration.

An empty readable kernel journal is reported explicitly as “no OOM kill
logged”; an unreadable journal is reported as unknown, never clean. A VM with
no swap gets a note, not a finding, because box lays none (#290).

`checkup` exits `0` when every check is clean and `1` when it reports a
finding or could not run a check, so scripts can distinguish a clean guest.

## Recipes: the `.box/` convention

A repo that wants to be easy to stand up in a box ships an optional `.box/`
folder — a runbook the agent you converged onto the box reads and follows
(install deps, start services, template env, seed data, smoke-test). It is
agent-facing documentation, not a host-executed script. See
[docs/box-recipe.md](docs/box-recipe.md).

## Uninstall

box is a Debian package, and `apt` removes it. While a host is set up for boxes the
package refuses to go, as nothing else keeps boxes off the host and its networks. So
either all of it goes, or first the boxes:

```sh
sudo box uninstall --everything       # the host as it was before box, Incus included

box teardown-host && sudo apt purge box   # the boxes, their network and box; Incus stays
```

After the second one `sudo apt autoremove --purge` takes Incus with all that is in it, if
it came with box. box's pin and source of it went with box, so an Incus that you keep that
way gets no more updates: to keep one, use `--keep-incus` below. Without `--purge` its data
stays, and a box installed later takes that for somebody's, and never deletes it. On a multi-user host, `box revoke <user> --purge` each granted
user first.

### Everything, Incus included

```sh
sudo box uninstall --everything --dry-run   # what goes, with sizes, and what stays and why
sudo box uninstall --everything             # shows the same list, and asks once
```

This leaves the server as it was before box: granted users with all they have,
boxes, images, box's network and firewall, Incus with its data, the packages
that box brought, their accounts, the kernel settings that Incus
changed, and box itself (#321). It goes by `/etc/box/host-record`, where
`install.sh` and `box setup-host` write each change down before they make it. On a
host without that record, where box came by a plain `apt install`, the command
refuses and changes nothing.

- **It goes on when your connection is lost**, as the systemd unit
  `box-uninstall`. The same command again follows it. After a power cut or an
  error, run it again: it goes on from what is left. Where `box` is gone by then, it
  is `sudo bash /var/lib/box-uninstall/uninstall.sh --work`, with the options you gave.
- **What box did not make stops it**, before anything is removed: another
  instance, volume, network, profile, image or project in Incus, by name, and a
  network ACL, address set, DNS zone, trusted certificate or server setting of yours.
  `--delete-others` deletes those too. `--yes` and `BOX_YES=1` answer the
  question, and are no yes to that. What somebody makes in Incus while it runs stops it
  too: it names that, says what is gone by then, and with which command it goes on.
- **What Incus is still at work on stops it** likewise, an import or a copy say, also when
  the command that began it is gone. It names that. An open session it just ends.
- **A graphics card that a box has stops it** as well: `box gpu take` first, so that
  the host has it back.
- **An Incus that was there before box stays**, with all that is in it, also where only
  its data was there. A host that had no more than the client, `incus-client`, had no
  Incus: what is in it now stops the command, as above, and the client stays.
- **What others need stays**: a package that another one needs, that you asked `apt` for
  since, or that is recommended by one that came after box, and
  IPv4 or IPv6 forwarding where something else, like Docker, needs it. The list
  names each and says why.
- **What you made your own stays**: a package that came with box, of which you turned a
  unit on or changed a file under `/etc`. A firewall of yours in `/etc/nftables.conf`
  keeps `nftables` so. A script of yours that only calls `nft` does not: the list says that
  the command goes, and `sudo apt-mark manual nftables` keeps it. This does not hold for
  Incus's own packages, nor for `apt autoremove --purge`: look at its list first.
- **A package of yours that needs Incus stops it** too: remove that one first, or use
  `--keep-incus`.
- **`--keep-incus` leaves Incus** installed and working: its packages, kernel
  settings, storage pool and `incusbr0`, and what box did not make. Its apt pin
  and source stay too, so `apt upgrade` keeps it updated within 7.0; box's daily
  timer goes. That Incus is yours from then on: a box installed later finds it
  there, and never removes it.
- **Not touched:** home directories (`~/.config/incus` stays), and boxes on other
  hosts. A disk given as `BOX_STORAGE_SOURCE` was formatted by host setup: it is
  empty afterwards, and what was on it before box is gone. Kernel modules
  stay loaded until the next reboot.

Exit status: 0 only when it has looked again and nothing is left, 1 when
something is, by name, 2 for a wrong call or no terminal and no `--yes`, 3 when
something that box did not make stopped it. `--dry-run` exits 0 also then.

`--dry-run --json` prints the list as one object: `items` go, `others` are not
box's, `keep` stays. `what` is for people; `kind`, `name` and `project` say the
same in parts. `bytes`, `project` and `why` are `null` where there is nothing to
say. A pool's `bytes` hold those of the boxes on it, so do not add them up:

```json
{"items":[{"what":"instance work (project default)","bytes":709644288,"kind":"instance","name":"work","project":"default","why":null}],
 "others":[{"what":"volume default/photos (project default)","bytes":0,"kind":"volume","name":"default/photos","project":"default","why":null}],
 "keep":[{"what":"package rsync","bytes":null,"kind":"package","name":"rsync","project":null,"why":"something else needs it, or somebody asked apt for it since"}]}
```

### A host that keeps a card for boxes

Neither `box uninstall` nor `box teardown-host` gives a card back to the host by
itself: that loads the host's driver, at a moment you choose. While one is kept for
boxes (`box gpu`) they stop before they remove anything and name the `box gpu take`.

## Non-goals

- **No unattended/CI bring-up.** The flow is interactive (log in, clone, ask
  the agent). Reproducible-by-construction provisioning is out of scope.
- **No credential storage or injection by the tool.** Boxes are creds-free;
  snapshots are the reuse mechanism, not a secrets store.
