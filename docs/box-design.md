# box design

`box` is a CLI that mints and manages **trust-less, network-isolated VMs**.
Every mint produces a blank box; what one becomes is converged inside it, by
its operator, afterwards (#214). It is infrastructure, not a project
provisioner.

See issue #3 for the full reframe and rationale. This doc captures the durable
design decisions.

## Principle: separate the tool from the agent

- **The tool** mints isolated boxes carrying a thin seed and **nothing else** —
  no agent, and since #214 no converger either. It knows nothing about projects,
  secrets, recipes, or memory.
- **The agent** — whatever the operator converged inside the box, never
  something a template shipped — reads an optional `.box/` runbook in a cloned
  repo and acts on it. The recipe's consumer is the reasoning agent, not host
  machinery.

## Boxes are strictly creds-free

`box new --name <n>` launches a blank box: the thin seed only, **no**
git credentials and **no** agent credentials. Since #214 there is no agent to
authenticate at the mint either — the operator converges one, then authenticates
it interactively *inside* the box:

- **The coding agent** — whatever the converge installed; e.g. `claude` →
  `/login` (paste-a-code OAuth: copy the URL, open it in your own browser, paste
  the code back). Works because the box is outbound-only; the tool never handles
  a token.
- **Git** — the operator adds their own PAT / `gh auth login` inside the box,
  once the converge has put `git` and `gh` there.

The tool stores and injects **no** credentials, ever. This dissolves the
multi-user problem: nothing shared, nothing committed.

## Snapshots are the reuse mechanism

Re-authing every fresh box would be toil, so authenticated state is reused via
snapshots, not a secrets store:

- `box snapshot <n> [label]` — checkpoint after login + clone.
- `box new --name <n2> --from <src>[/<snapshot>]` — clone an existing box
  or snapshot (authed state and all). Isolation is preserved: the clone keeps
  the `box-profile` profile + `boxnet`.
- `box restore <n> <snapshot>` — roll a box back to a checkpoint.

Log in once → snapshot → spin up authed boxes from it.

One checkpoint box takes itself: **`pristine`**, marked on every fresh mint
after cloud-init and before anything converges the guest (#104). That instant —
pristine Debian plus box's thin seed — is the state "back to pristine Debian"
names, it lasts a few seconds, and nobody is standing there to snapshot it.
`box restore <n> pristine` undoes a convergence run wholesale, because what one
installs is box-local and file-shaped. A `--from` clone takes no
`pristine`: it never has the moment, so it inherits its source's snapshots or
has none, and box refuses to label a worked-in state as pristine. On a `dir`
pool the mark would be a full copy rather than a CoW one, so the mint skips
it loudly.

Snapshots are in-box state: `box rm` deletes a box *and* its snapshots, and a
clone still lives on the same host. The off-host mechanism is `box export` /
`box import` (#70) — one portable backup tarball, snapshots included by
default, that survives `rm`, a host teardown, an upgrade, a move. The split
of truths is the design: everything `incus import` restores is the artifact's
(disk, config, snapshots); everything box re-stamps on import is the current
host's (the `user.box=1` boundary tag, the `box-profile` placement, a fresh
machine identity via the same `reset_identity` a clone gets, limits for CPU and
memory where the file has none, and the record that the trip happened). That last
one is #131, and it is deliberately *not* `origin=import`: `origin` says how the instance came into **being** — mint or
clone — and the import is a third, orthogonal fact. Overwriting `origin` would
make an exported clone come back claiming to be an import, with its
`origin.from` lineage left unreadable, so the import gets its own keys and the
artifact's mint stamp survives the trip untouched. Auth state
rides along deliberately — and because scrubbing a disk image is a promise
tarball surgery cannot keep, export shouts that the file is a credential
instead of pretending to sanitize it.

## One seed: box mints, it does not converge (#81, #159, #214)

Every ordinary mint uses one **thin, creds-free seed** — base image,
no user at all (#291: box creates none; a role does), curl, ca-certificates,
chrony and a fixed 1GiB `/tmp`. The toolchain (`python3-venv`, `shellcheck`) and a
swapfile are convergence (#290). There is no role axis and no
second shape; the seed collapsed to the agent-class hygiene because that is the
one the fleet measured.

**What a box becomes is not box's to install.** box provisions and manages VMs
and does not converge them, so the mint hook, the pin it resolved and the stamp
that recorded it are all gone: an operator opens `box root <box>` and runs
their own converger inside the guest. That inverts nothing about the split
cloud-init was chosen against — a first-boot one-shot is not convergent, not
re-runnable and only parse-and-grep testable, while a convergence run is an
idempotent script that can bring an *existing* box to a newer spec — it simply
moves who runs the second half. It also decouples the release trains
completely: a converger revision added after a box release needs no box change
and no box release, and box reads no variable naming one, so a mint makes no
network request for a pin and works offline.

box's seed suite holds the line with fail-closed absence greps: no agent CLI,
no docker, no tailscale, no context-file heredocs, and no installer line in any
seed. `curl` and `ca-certificates` stay, and their reason changed: they carry
the *operator's* installer, whose first line is a `curl … | bash` inside the
box.

Resource shape is independent of all of this: `small=2/2GiB/20GiB`,
`medium=4/8GiB/60GiB`, and `large=8/16GiB/120GiB`, resolved in the order
explicit flag, `BOX_*` environment, named size, then seed/default.

## Root in the box (#177, #291)

box makes no user: `box shell` and `box exec` enter as root. What keeps a box from this
host is its VM and the host's firewall. Both are outside the box, so root in it cannot
turn them off. A role that wants less inside makes a user without sudo.

## The box announces itself to the agent

Every coding-agent box gets a global agent-context file
(`~/.claude/CLAUDE.md`, `~/.codex/AGENTS.md`, `~/.grok/AGENTS.md`) telling the
agent it is running in a box (trust-less, ephemeral, creds-free) and to treat a
repo's `.box/` folder as its bootstrap runbook. No "tell it" step, no host
execution. box does not write that file and never did: it is rendered by
whatever converges the box, from one shared template (#81) — including the #80
guard: never run `box setup-host`,
`box teardown-host` or the drill inside a box; a nested box stack claims the
guest's own uplink subnet and silently breaks its networking.

## `.box/` is optional, agent-facing documentation

Not host-executed shell. A repo that wants to be easy to stand up in a sandbox
ships a runbook (prose + optional scripts the agent may run). A repo that does
not, you set up by hand. The tool enforces no contract; there is no `install`.

## What box owns, and what it doesn't

Boxes are ordinary Incus instances, tagged `user.box=1`. That makes every
Incus verb a candidate feature request — `rename`, `info`, `file push`, on
forever — and wrapping them one at a time grows a worse `incus`. The rule:

> **box owns a command when it must enforce an invariant Incus cannot see:**
> the `user.box=1` boundary (never touch an instance we didn't mint), the
> isolation stack (`box-profile` profile + `boxnet` + the host firewall), or the creds-free
> snapshot→clone workflow. Everything else is Incus's job.

The rule cuts both ways, and that's the point:

- `rename` **is** ours — not because it adds logic to `incus rename`, but because
  resolving the name *is* the logic: check the tag, apply `--remote`, and notice
  the box is running (Incus won't rename a running instance) so we can say "stop
  it first" rather than leak an Incus error.
- `incus config set security.nesting=false` is **not** ours. It dismantles the
  trust boundary; wrapping it would imply we bless it.

Two mechanisms keep this honest.

**The command table** (`CMDS` in `bin/box`) is the single source of truth
for what exists, its synopsis, its help line, its preconditions and what runs.
Dispatch and help are both rendered from it, so the help cannot describe a
command that doesn't exist — the failure that produced #8. A thin verb is one
row; a verb that can't be expressed as a row and enforces no invariant of ours
doesn't belong in the tool.

**The escape hatch** — `box incus <box> -- <args...>` — resolves and
tag-checks the box, then hands the rest to Incus verbatim. It means "no" to a
proxy request is not "you can't do that", and it keeps the one rail that matters:
you cannot aim it at an instance box didn't mint. If the command can move
the box off the isolation stack (profile, network, device, `security.*`), it
warns and proceeds — from there the trust boundary is yours to keep.

## Isolation

Dedicated NAT bridge `boxnet`, plus box's own nftables tables, which drop
RFC1918/CGNAT/link-local egress, instance → host, host → instance and box → box. Entry is `incus exec` over the local socket — no inbound path. The VM is
the trust boundary.

**A box reaches the public internet and nothing else — including no other box.**
That last clause is the one that was assumed and turned out to be false, so it
is spelled out here with the mechanism, and `drill/` tests it on every run.

- **Box → host, LAN, RFC1918, CGNAT, link-local; host → box:** table `inet box`
  (`host/box-firewall.sh`). It was an Incus ACL as well until 0.12.0. Two layers that
  one `nft flush ruleset` removes together are one layer with two things to repair
  (#330). In place of the second, Incus does not start unless the first loads (#327).
- **The rules name no address.** They say "the gateway" as "an address of the
  interface the packet came in on" (`fib daddr . iif type local`), so one unit can load
  them before Incus and before there is a bridge.
- **Box → box: an nftables *bridge-family* rule** (`host/box-firewall.sh`).
  It cannot be an L3 rule. Two boxes on one bridge share an L2 segment, so
  their frames are *switched* between bridge ports and never traverse the
  netfilter path an L3 rule lives on — the ACL of the time looked airtight (it dropped
  `10.0.0.0/8`, which contains `boxnet`) while box→box was in fact wide open.
  A live probe found box A's SYN arriving at box B. The bridge family's forward
  hook fires exactly on port-to-port frames, which on this bridge means box→box
  and nothing else: gateway traffic and routed egress are delivered locally, not
  forwarded. Dropping every forwarded frame therefore isolates the boxes and
  costs them nothing.
- **Box → box by NAME:** `dns.mode=none` and dnsmasq's `dhcp-ignore-names`. dnsmasq
  on the gateway held a record for every instance, so a box could enumerate its
  siblings even where it could not reach them. Blocked connections with open
  reconnaissance is not isolation. The first setting stops the records that Incus makes,
  the second those that dnsmasq makes of the names in DHCP requests (#347). A box's
  own resolver does not ask for a name without a dot, which hid the second kind, so
  `box doctor` and the drill ask the gateway itself. `no-hosts` keeps the host's
  `/etc/hosts` from boxes as well.
- **IPv6:** off (`ipv6.address=none`), and that is a *contract*, not a default.
  `inet box` drops it from boxes as well.
- **`security.ipv4_filtering`: deliberately NOT used.** It breaks the box's
  networking (in-box Docker cannot pull or run a container). Tested, vetoed.

The rule that keeps this honest: **isolation claims are tested, never reasoned
about.** The box→box hole existed because a plausible code reading said it could
not. See `drill/RUNS.md`.

## Disk: no more is promised than there is (#340)

A full disk took a whole host down. So every disk has a maximum, and the sum of all
maximums, the unused part of all grants, what snapshots and images hold, and a
reserve is never more than the pool. `host/disk.sh` computes that once; `box disk`,
`box doctor`, the warnings and every refusal use it.

- **Incus is the judge.** box sets `limits.disk` per pool on the `default` project
  before it makes something, and Incus checks it in the transaction that makes the
  record. That settles two callers at once, and plain `incus`. It is why each
  instance needs a root size.
- **What Incus takes on trust** (#356). An import is held to the size that the file
  states, and not always to that of the disk in it. In Incus 7.0.2 that is an optimized
  file (`--optimized-storage`), and a normal one whose `expanded_devices` state another
  size than its `devices`; custom volumes have the same import. A disk of 30 GiB came in
  as one of 4 and could be filled. No project setting stops an import
  (`restricted.backups` is about making them), and a btrfs limit set again is that of the
  image as it is. So `box import` reads the file itself before Incus gets it, entry by
  entry, and takes only what an export of Incus holds, each thing once, with no image
  larger than the size it goes by. Whatever Incus reads out of the YAML, there is nothing
  else to unpack. Then it compares with the sizes that Incus has, of the box and of each
  snapshot, whose size comes back with a restore; and it has Incus compare the size with
  the image before the first start. For plain `incus import` there is no wall. The sums
  take what a disk uses where that is more than its maximum, and `box disk` and
  `box doctor` name it. The limit that box gives Incus still adds up maximums, as
  Incus does. Only a pool of its own (`box grant --pool`) holds such a user.
- **Root in a container can make btrfs subvolumes**, and those are not in the count of
  the container (Incus's own documentation says so). box sees them as shared.
- **Snapshots count with all they refer to**: what a pool uses less what the live
  disks have to themselves. Nobody but root can ask btrfs per snapshot, and this
  sum is never too low.
- **The pool's file is reserved in full** (`fallocate`, and `nodiscard` so that it
  stays so). `df` is asked before, never found out by filling the host.
- **A granted user is kept to one pool by its name**
  (`restricted.storage-pools.access`), never by a limit of 0 on each other pool: that
  left out every pool made later, and blocked the project once the pool was gone (#348).
- **Btrfs can lose count** when snapshots are deleted, and then does not hold the
  size of a container. Only root can count anew, so the nightly update does, and
  box says it meanwhile. A pool that is reserved keeps the host safe in any case.
  Its simple quotas do not lose count, but were worse (Incus 7.0.2, kernel 6.12): a
  restored container has no limit at all, and one with a snapshot is full once it has
  rewritten its own data, as what the snapshot keeps stays on the box's account.

## A graphics card belongs to one side at a time

Incus passes a card through to a VM, and that is what `box gpu` uses: one device,
`gpu`, in one fixed form. What Incus does not have is an owner for the card between
two starts. At each start of the box it unbinds the host's driver, whether that is
in use or not, and at each stop it gives the card back. NVIDIA's driver waits in
the kernel for its last user, without end, and what asked it to go hangs along.

So box moves a card once, and keeps it:

- **Three states**: the host's, kept for boxes (`vfio-pci` has it, `/etc/box/gpus`
  names it), and kept with a device on one box. Which box is read from Incus each
  time; there is no second record of it that could be wrong.
- **The host lets go through `rmmod`**, which refuses a driver in use at once. box
  never unbinds a host driver. `driver_override=vfio-pci` is set before, so that a
  driver that is loaded again in between cannot take the card. Failure puts
  everything back. Everything that can refuse is asked before a box is stopped.
- **The text console** is let go before the `rmmod` and taken again after a `take`
  or a failure. In the kernel's source it holds nothing that `rmmod` minds; NVIDIA
  says it pins the driver. The write is harmless where it is not needed.
- **Off before on.** The device leaves the old box before it reaches the new one,
  and both are stopped. What ends in between leaves the card with nobody, and the
  same command goes on from there. `box restore` brings devices
  along, so with a card it does not run beside a `give`, and one that would change who
  has the card is refused. `box new --from` leaves the card out of the copy itself.
- **Never by force.** A box with a card is stopped by its own shutdown or not at
  all: a card cut off in its work may not reset until the host restarts.
- **`box-gpu.service`** claims the kept cards at boot, before the host's drivers
  are loaded and before Incus. It is the package's, and runs only where the record
  names a card. An install or upgrade of box never starts or stops it. If it fails, nothing else on the host waits for it:
  one bad card should not keep every box down. `box start` then refuses the box
  that has the card. `incus start` and Incus's own start at boot do not ask box.
- **`box import` still takes no file with a card.** An address is a fact about the
  old host. `box export` refuses, rather than import making an exception.
- **Nothing is different where nobody uses it.** The first `give` or `take` makes
  `/etc/box/gpu.lock`. Without that file no other command asks Incus or the host
  about cards, but for the grants below.

Only VMs: a container with a card has the host's own driver in it, which is a door
through the isolation. Moving a card is root's, as it is the whole host's; the box
can be in any project.

`box grant` always sets `restricted.devices.gpu` to `block` (#346): incus-user makes its
projects with `allow`. It opens nothing else that leads to a card. Incus 7.0.2 blocks
`pci`, `usb` and `unix-*` devices and `raw.*` keys in a restricted project unless the
project allows them. While a box in it has a card, a project is on `allow`, since Incus
refuses to add the device otherwise, and `box doctor` names one that is open without.
The key has no list of addresses, unlike the one for PCI devices. While it is open the
user can act at any moment, so nothing that box read earlier counts. `give` and `take`
close the project before the card goes on: Incus refuses that as long as an instance or
a profile there has a card, and that refusal is a failure of the command. At the end
they read once more who has the card. An interruption is put right by the next `give` or
`take`.

## Multi-user hosts: access tiers

The daemon socket is binary — `incus-admin` holds everything on the machine —
so a shared host needs a second tier, and Incus ships one: **incus-user**
confines each user of its socket to an auto-created project `user-<uid>`,
behind a restricted certificate that cannot name any other project. The tier
is decided once, from what the process may do (`box_tier()`: UID 0 or
`incus-admin` → admin; may open incus-user's socket → restricted; neither → none),
and every tier-aware verb reads that one function.

**The socket goes by user, not by group** (#354). Incus gives it to the group `incus`,
and a group cannot be taken back: a file of the user's with the setgid bit has it for
ever, and any other user can run that file. So a drop-in of `incus-user.socket` takes the
group's access away, and sets an ACL from `/etc/box/users.acl`, one line for each granted
user, whenever systemd makes the socket. Without the list nobody gets in. incus-user
itself goes by the uid of its caller and asks for no group. The same trick works with
`incus-admin`, but whoever is or was in it is root's equal anyway.

What incus-user does *not* do is honor box's contract (#74):

- it pins each user's project to a private auto-created bridge
  (`incusbr-<uid>`) — a stock NAT bridge with **none** of the hardening: no
  firewall, no `dns.mode=none`, no resolver pin, IPv6 on;
- it blocks snapshots — box's entire reuse workflow;
- it allows every graphics card of the host, in a container too (#346);
- the `box-profile` profile lives in the default project, invisible to theirs.

So the tier is an **admin-run convergence** (`box grant <user>`), not a
group membership: touch incus-user once as them (the project is created lazily;
nothing exists to converge until it does), then rewire the project — network access narrowed to `boxnet` **and only
`boxnet`**, snapshots allowed, graphics cards blocked, the shipped profile installed. Narrowing is
the load-bearing decision: granting `boxnet,incusbr-<uid>` (the obvious fix)
would leave an unhardened NAT bridge one `--network` flag away from any box
they mint. With the private bridge unreferenced (its `eth0` is removed from
their default profile) and outside `restricted.networks.access`, the hardened
network is not their default placement — it is the only placement their
certificate can express. The grant survives incus-user restarts by that
tool's own design (it configures a project only at creation), and a restricted
certificate cannot widen its own project — both measured, not read.

Cross-USER isolation is the same mechanism as cross-box isolation, on
purpose: their instances share `boxnet` with everyone's, and the bridge-family
drop + port isolation + boxnet's DNS settings already make any two boxes strangers.
A restricted user CAN strip `security.port_isolation` from the profile copy
in their own project — or skip the profile entirely and attach `boxnet` raw
(`--network boxnet`); the network must be usable for the profile to work, and
Incus has no allow-via-profile-only lever. So the guarantee is scoped, and
said plainly: **per-NIC port isolation is guaranteed for box-minted
instances; a raw attachment keeps every network-owned control
(its DNS settings, the resolver pin) and every host-owned one (box's nft
tables) — losing only the redundant per-NIC L2 layer.** Scoped, and measured:
`drill/multiuser.sh` criterion (m) launches exactly that raw instance and
probes egress, RFC1918, both sibling directions and name enumeration from
inside it. Defense in depth, every layer measured (criteria a–n).

`box revoke` is two strengths: bare, it closes the socket to them — their boxes keep
*running* (revoking a person does not kill their workloads), and `grant` restores
everything. A connection that is open already goes past the socket, so revoke takes
the project out of their certificate too; only a command that runs in a box goes on
until it ends. `--purge` then deletes their world (boxes, images, project, private
bridge, trust-store certificate) and asserts the absence afterwards. It has no need to
end their processes: none can touch incus-user again, which would make the project anew
with stock, unhardened defaults. `grant` opens the socket last for the same reason
(#350): a run that ends anywhere before, by `kill -9` or a power cut too, leaves no user
holding an un-narrowed one. Its own first contact runs as the user, with
`CAP_DAC_OVERRIDE` to get past the socket's mode, and a home of root's.

## box is a Debian package (#332)

`dpkg` and `apt` do what box did itself before: put files in place, replace them,
go back a version, remove them, bring Incus and the rest, and go on after a power
cut. So box has one version, for the whole host.

- **No `apt` repository, so no signing key.** The package is a file on the GitHub
  release with its checksum, and `install.sh` checks that before it installs. The
  cost: nothing updates box by itself.
- **`install.sh` stays**, because `apt` can take Incus 7.0 only when the pin and
  backports are there before the package that needs them, and because the record of
  the host as it was has to be made before `apt` changes it.
- **The host stack is not the package's.** Pool, network and profile live in Incus
  and need answers, so `box setup-host` makes them. While they are there the package
  refuses to be removed: its firewall is what keeps boxes off the host.
- **The record keeps the packages.** By default `apt autoremove` leaves some 300 of them,
  as each recommends another. With its options for recommended and suggested packages off
  it takes exactly those on an empty host, but it knows only what nothing needs, not what
  was there before box: on a host with Docker of its own it would take 30 more,
  `docker-cli` and `git` among them. So `box uninstall --everything` takes what both say:
  `apt` with those options, and the record. A package that came after box may use one that
  it only recommends, so for those a recommendation counts.
- **A record can be out of date.** An install can fail before it changes anything, and the
  host lives on. `apt` writes `apt-began` into the record right before `dpkg` runs. Without
  that line, or once all that box brought is gone, the next install begins the record anew
  (`record_holds` in `host/record.sh`). After a power cut inside `dpkg` it stays.

## Non-goals

- Interactive-first: install and setup prompt by default (`BOX_YES=1` and the
  CI rehearsal job are the sanctioned unattended paths).
- No credential storage or injection by the tool.
