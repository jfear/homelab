# toot — always-on network services (Lenovo M720q)

Fedora CoreOS / uCoreOS. The one machine that must never be down, so changes go
through Ignition where possible and quadlets for services.

## Current state

Installed and up (2026-12): `fedora-coreos:stable` 45.x, NIC `enp0s31f6`, MAC
and IP from `secrets/inventory.toml` (gitignored). Secure Boot is **disabled** in
firmware setup. Deployed storage, the baked-in `uptime-kuma` quadlet, and the
`technitium` DNS quadlet below; other services are still to be defined.

`install.env.j2` pins the kexec install target; `just build toot` renders it to
`install.env` (gitignored):

```sh
INSTALL_DEV=/dev/disk/by-id/nvme-<disk-model>_<disk-serial>_1
```

## Persistent data disk

The 2 TB SATA HDD (`hosts.toot.disks.data` in `secrets/inventory.toml`) holds
service configuration and data. Ignition creates one GPT partition `data` with
an ext4 filesystem (label `data`, `-m 1`) and mounts it at `/var/mnt/data`
(`with_mount_unit: true`). Both `wipe_table: false` and `wipe_filesystem: false`
are set, so reprovisioning verifies and reuses the disk instead of wiping it.
The reprovision safety gate also refuses to install if `INSTALL_DEV` resolves
to `disks.data`.

The mount root is owned by `core` (mode 0755) so services can create their own
subdirectories. Service quadlets should keep persistent state under
`/var/mnt/data/<service>/` rather than in Podman volumes or the ephemeral root
filesystem. For rootful bind mounts, use `:Z` (or `:z`) so SELinux labels the
ext4 path for containers.

Routine reprovisioning uses **kexec**: the recipe builds a live initrd with
`INSTALL_DEV` and `toot.ign` baked in plus the live rootfs concatenated,
copies it over SSH, and kexecs into the live installer. It does not touch the
ESP or firmware boot entries, and needs no HTTP/DHCP/TFTP server. Console access
(physical or serial) is mandatory because there is no firmware fallback after
`kexec -e`. Verified on toot end-to-end, including repeated back-to-back runs:
the fresh install has `kexec`, `uptime-kuma` active, `toot` hostname, Fedora
boot entry, and no general marker.

### Reprovision (kexec, embedded rootfs)

```sh
just build toot && just validate toot     # render + check the host Ignition
just reprovision toot uptime-kuma         # kexec, reinstall, verify
just verify toot uptime-kuma              # independent post-reboot checks
```

Details, safety gate, abort window, host-key change, and failure modes:
`docs/runbooks/reprovisioning.md`.

### First install (only for a blank disk)

Use the stock live USB + general Ignition hosted from the laptop, then apply
`toot.ign` with kexec; see `docs/runbooks/initial-install.md` and
`just first-install toot`.

## Baked-in system quadlet: uptime-kuma

First service, and the reference example for provisioning quadlets rather than
syncing them. `toot.bu.j2` writes
`/etc/containers/systemd/uptime-kuma.container` (mode 0644); Podman's systemd
generator turns it into `uptime-kuma.service` at boot. It is **rootful**, so it
starts from the system manager with no `core` login session and no
`loginctl enable-linger`. Data lives on the persistent data disk at
`/var/mnt/data/uptime-kuma`, bind-mounted to `/app/data` inside the container
(`:Z` for SELinux, and `RequiresMountsFor=/var/mnt/data` so the mount unit is
ready first). The old empty `uptime-kuma-data` Podman volume is no longer used.

```sh
just build toot && just validate toot      # render + check locally
just reprovision toot uptime-kuma          # bake it in, then verify it is active
ssh core@<toot-ip> systemctl status uptime-kuma.service
ssh core@<toot-ip> journalctl -u uptime-kuma -f
# http://<toot-ip>:3001 — first visit sets the admin password
```

Changing it means editing `toot.bu.j2` and reprovisioning: Ignition is
first-boot only. `just sync toot` does **not** touch `/etc/containers/systemd`,
so the two channels don't fight. The image is pinned by digest; update it by
editing the `Image=` line (the digest is the multi-arch index digest from
`docker.io/louislam/uptime-kuma:2`).

## Technitium DNS Server (primary; ivy backup deferred)

`toot` is the primary LAN DNS resolver and ad/tracker blocker. It runs rootful
as a baked system quadlet (`/etc/containers/systemd/technitium.container` →
`technitium.service`), publishes DNS on `<toot-ip>:53` (UDP and TCP) and the web
console/API on `<toot-ip>:5380`, and keeps all state on the data disk:

```text
/var/mnt/data/technitium -> /etc/dns:Z
```

Technitium has no declarative config file: `dns.config`, `auth.config`, and the
zone files are not meant for hand-editing, and the `DNS_SERVER_*` environment
variables are only read when `/etc/dns` is first initialized. The split is
deliberately simple:

- `toot.bu.j2` renders `/etc/technitium/technitium.env` (mode 0600) from
  `[technitium]` in `secrets/inventory.toml`, with the admin password pulled
  from Proton Pass at render time (`secrets/technitium.env` holds a `pass://`
  reference to the same vault login item the browser extension autofills —
  see `inventory/technitium.env.example`). On a **fresh** `/etc/dns` it sets
  the server domain, admin password, recursion scope, forwarders, and
  blocking with the block lists. After first start the env file is inert.
- Everything else — the `home.arpa` zone, host A/PTR records, manual
  allow/block entries, and any settings change — is done **once in the web
  console** and persists in `/var/mnt/data/technitium` across reprovisions
  (the data disk is never wiped). Reprovisioning toot therefore does *not*
  reset the DNS config.

### First-time setup / rebuild runbook

Needed once after a brand-new `/etc/dns` (first install, wiped data disk, or
the deferred ivy backup). Console: `http://<toot-ip>:5380`, login `admin` /
the Proton Pass item (see `inventory/technitium.env.example`; Firefox
autofills it once the item's URL matches the console address).

1. Settings → general: verify server domain (`toot.home.arpa`), recursion
   *AllowOnlyForPrivateNetworks*, forwarders and blocking — these come from
   the env file on first start; confirm they took effect.
2. DNS/Zones → Add Zone: primary zone `home.arpa`.
3. Add one **A** record per host in `secrets/inventory.toml`
   (`toot.home.arpa`, `ivy.home.arpa`, `laptop.home.arpa`,
   `dataripper.home.arpa` → their IPs) with *Create PTR record* checked;
   this auto-creates the reverse zone. TTL: 300 s.
4. Optional: manual entries under Allowed/Blocked domains in the console.
5. Settings → Block Lists → update now, then verify (commands below).

Before wiping `/var/mnt/data` or migrating to an ivy backup, snapshot the
state: `tar czf technitium-$(date +%F).tar.gz -C /var/mnt/data technitium`
(container must be stopped, or accept a possibly-inconsistent copy).

### Local domain

The local zone is `home.arpa`: RFC 8375 reserves it for residential networks.
`.internal` is ICANN's private-use alternative; avoid `.local` (reserved for
mDNS) and `.lan` (uncoordinated/not reserved). Every host in
`secrets/inventory.toml` becomes `<host>.home.arpa` (`toot.home.arpa`,
`ivy.home.arpa`, `laptop.home.arpa`, `dataripper.home.arpa`) with a matching
reverse PTR in `0.0.10.in-addr.arpa`. Point the router's DHCP DNS list at toot
first (then ivy once the backup exists, then Cloudflare as suggested fallback)
and advertise search domain `home.arpa` if the router supports it, so short
names like `ssh toot` work.

Filtering uses OISD Small and StevenBlack unified hosts (Technitium parses both
hosts-file and Adblock Plus formats); upstream forwarders are Cloudflare
`1.1.1.1`/`1.0.0.1`. Optional manual allow/block entries are managed in the
web console.

```sh
just build toot && just validate toot     # render + validate
just reprovision toot technitium          # bake in + verify technitium.service
just verify toot technitium               # independent post-reboot checks
ssh core@<toot-ip> systemctl status technitium.service
ssh core@<toot-ip> journalctl -u technitium -f
curl http://<toot-ip>:5380/api/status
dig @<toot-ip> toot.home.arpa
dig @<toot-ip> example.com
dig @<toot-ip> doubleclick.net             # 0.0.0.0 when blocking is loaded
dig @<toot-ip> -x <toot-ip>                # toot.home.arpa.
# Web console: http://<toot-ip>:5380 (admin / Proton Pass item)
```

The image is pinned by digest (`docker.io/technitium/dns-server:15.6.2` +
digest); bump it deliberately like the other pinned images. The admin password
lives only in the Proton Pass item (`secrets/technitium.env` references it) and
is *used* only on a fresh `/etc/dns`. To rotate: change it in the web console,
then update the same vault item — autofill and future rebuilds pick it up with
no repo change and no reprovision. (`[technitium]` in `secrets/inventory.toml`
no longer holds a password — the vault item is the only copy.)

**ivy backup (deferred):** once toot is verified, the same pattern goes on ivy
with `/var/mnt/models/technitium -> /etc/dns:Z`, its own env render (ivy
server domain), and the setup checklist above — or seed it from toot's state
tarball. Each node then serves `home.arpa` and the block lists independently,
so local names and blocking stay up if toot is down.

## Conventions

- `quadlets/{networks,volumes,containers,pods}/` mirrors
  `~/.config/containers/systemd/`. `just sync toot` pushes it.
- Services that should survive reboot get `[Install] WantedBy=default.target`.
- Always-on services that must start without a login session go in
  `toot.bu.j2` instead: `storage.files` at `/etc/containers/systemd/<name>.container`
  (rootful) with `[Install] WantedBy=multi-user.target`. Rootless baked units
  would go in `/etc/containers/systemd/users/` and still need lingering.
- Shared units used by toot *and* another host live in `shared/quadlets/` and
  are copied into this tree (or symlinked) at sync time — decide once you have
  a second host that needs them.
- Anything with a secret uses `EnvironmentFile=` pointing at a host-only file,
  or systemd `Credential=`.
- Persistent service configuration and data belongs under `/var/mnt/data/`
  (never the system disk), with one subdirectory per service.
