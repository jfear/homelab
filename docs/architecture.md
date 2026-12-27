# Architecture

## Hosts

| Host | Hardware | OS | Always on | Role |
|---|---|---|---|---|
| laptop | laptop | Fedora Atomic (COSMIC) | yes | interface, toolboxes, `just` driver |
| dataripper | desktop | Fedora CoreOS | no | burst dev environment (WoL) |
| toot | Lenovo M720q | Fedora CoreOS / uCoreOS | yes | network services |
| ivy | Framework Strix Halo | Fedora CoreOS | yes | AI inference only |

## Persistent storage

- **toot** — 2 TB SATA HDD, partition `data`, ext4 label `data`, mounted at
  `/var/mnt/data` (`with_mount_unit: true`). `toot.bu.j2` sets
  `wipe_table: false` and `wipe_filesystem: false`, so reprovisioning reuses
  it. Service configuration/data belongs under this mount (for example
  `/var/mnt/data/uptime-kuma`, `/var/mnt/data/technitium`). The reprovision
  safety gate refuses `disks.data` as an install target.
- **ivy** — 2 TB NVMe `models`, XFS, mounted at `/var/mnt/models`; see the AI
  model lifecycle below.
- **dataripper** — second NVMe (`data`), ext4 `core-home`, mounted at
  `/var/home/core`; see `hosts/dataripper/README.md`.

## Two delivery channels

1. **Ignition (Butane)** — immutable boot-time facts. `hosts/<host>/<host>.bu.j2`
   is the source; `just build` renders it to `<host>.bu`, then produces
   `<host>.ign` (both gitignored). Ignition is
   first-boot provisioning: the config is applied when the host is installed or
   reprovisioned, not to a running host (see `docs/runbooks/reprovisioning.md`).
   Use it for users, keys, kernel args, filesystems, hostname, baked-in units
   and always-on quadlets (see below). `shared/ignition/general.bu.j2` is a
   separate, hostless general Ignition for the live-USB first install (SSH keys
   plus a marker file only); `just build-general` renders it.
2. **Quadlets** — services. `hosts/<host>/quadlets/` (`*.container.j2`) is
   rendered into `artifacts/render/<host>/`, rsynced to
   `~/.config/containers/systemd/` and `systemctl --user daemon-reload`-ed.
   Fast iteration, no reboot. `--delete` makes that remote directory
   repo-managed.

A quadlet can also be **baked into Ignition** (`storage.files` at
`/etc/containers/systemd/<name>.container`) when it must start without a login
session. Podman's systemd generator picks it up at boot. Use rootful +
`[Install] WantedBy=multi-user.target` for that; rootless baked units live in
`/etc/containers/systemd/users/` and only run while the user session (or
lingering) is active. The tradeoff: no live updates, change = reprovision.
Reference example: `hosts/toot/toot.bu.j2` (uptime-kuma).

## Provisioning channels

- **First install (physical, once):** boot a stock Fedora CoreOS live USB and
  run `coreos-installer install <INSTALL_DEV> --ignition-url
  http://<laptop-ip>:8000/general.ign --insecure-ignition` on the console. The
  laptop serves the general Ignition with `just build-general` +
  `just serve-general` (`hosts.laptop.ip`, never `0.0.0.0`; it prints a
  LAN-only *runtime* firewall rule, lost on reboot/reload by design). The fetch
  is plain HTTP with `--insecure-ignition`, so keep laptop and target on a
  trusted LAN. `just first-install <host>` prints the exact commands. The
  installed system has SSH access and `/etc/homelab/provisioning-stage`
  containing
  `general`, and no host-specific settings yet. See
  `docs/runbooks/initial-install.md`.
- **Routine reprovision (remote):** `just reprovision <host> [service]` builds
  the host-specific Ignition and a customized live initrd with the live rootfs
  embedded, copies kernel + initrd to the host over SSH, loads and executes it
  with kexec, then waits for the fresh install and runs `just verify`. No ESP
  staging, boot-variable changes, DHCP/TFTP/HTTP boot server, or NIC driver
  table dependency. Console access (physical or serial) is mandatory because
  there is no firmware fallback after `kexec -e`. `just verify <host> [service]`
  checks hostname, failed units, the baked service, the Fedora boot entry,
  `command -v kexec`, and absence of the general marker. SSH host keys change
  on every reinstall; `reprovision` forgets the old key (`ssh-keygen -R <ip>`)
  and reconnects with `accept-new`. See `docs/runbooks/reprovisioning.md`.
- **Artifact caches:** gitignored under `artifacts/` — `pxe/` live kernel,
  initramfs, rootfs (~930 MiB shared by all hosts), `kexec/<host>/initrd.img`
  (~1 GiB per host), and `general/` for the general Ignition.
  `just clean-artifacts` purges the pxe/kexec/iso caches.

## AI model lifecycle (ivy)

- Official Gufo model quadlets use `ghcr.io/gufo-org/toolboxes/gufo-runtime`
  pinned by digest (0.44.0), mounted `/var/mnt/models/gufo:/models:ro,z` and
  `~/.local/state/gufo:/var/cache/gufo:rw,z`, with official health/restart
  settings. Legacy `ds4.container` and example `ollama.container` remain.
- All model units have **no `[Install]` section**: nothing auto-starts at boot.
  They live in the sync channel (`hosts/ivy/quadlets/`, `just sync ivy`), not
  baked into Ignition.
- `hosts/ivy/model-registry.json` defines aliases, ports, pi metadata, legacy
  stop units, and memory/solo rules. `just serve ivy <alias> [alias...]`
  validates the set before stopping anything, stops non-target managed/legacy
  units, and starts targets. Managed Gufo targets block on `/ready` and
  regenerate the active-only `providers.ivy` entry in local
  `~/.pi/agent/models.json`; the legacy `ds4` target is fire-and-forget (no
  `/ready` gate, never added to `providers.ivy`; `ivy-ds4` stays unchanged
  and any stale managed `providers.ivy` entry is cleared). `just unserve ivy` unloads;
  `just logs ivy <alias>` follows; `just models-json ivy` refreshes.
- `just model-ps [host]` is the read-only view of that state: it collects unit
  state, cgroup memory, the `rss_mib` Gufo logs per request, and `/proc/meminfo`
  over ssh, joins them with the registry, probes `/ready` and `/v1/models` on the
  LAN address, and warns (on stderr) about budget/policy violations, loaded
  units missing from the registry, and a served model id that differs from the
  registry. Per-model RSS is the server's resident set only — quantised weights
  are pinned unified memory on Strix Halo, so the host used/available line is
  what shows real headroom. `JSON=1` gives machine output, `NO_PROBE=1` skips
  the HTTP probes.
  That file is **laptop-owned**: pi clients on other machines have no repo
  checkout and never read ivy's unit list, so `serve`/`unserve`/`models-json`
  push the rendered `providers.ivy` to every host in `PI_CLIENTS` (default
  `dataripper`) best-effort — offline clients are skipped, never fatal. Fetching
  the client's file first and rendering over it keeps providers it owns, and
  `just pi-push <client>` runs the same step by hand.
- DeepSeek V4.1 Flash Q2 (`deepseek41-q2`) is exclusive; at most two other text
  models run together within the registry budget. Official weights are installed
  with `just gufo-install ivy <id>` under `/var/mnt/models/gufo/<id>/`; legacy
  DS4 weights (`/var/mnt/models/ds4`, `ivy-ds4` pi provider) stay for DS4-only
  models.
- Gufo state (`--cache-disk`/digest cache) lives under
  `/var/home/core/.local/state/gufo`; DS4 KV cache under
  `/var/home/core/.cache/ds4-kv`; neither is in the repo.
- GPU: `core` in `video`+`render` (Ignition oneshot copies the FCOS
  `/usr/lib/group` definitions into `/etc/group` before `usermod`),
  `/dev/kfd` + `/dev/dri` + `GroupAdd=keep-groups` (rootless Podman/crun), and
  the SELinux `container_use_devices` boolean enabled by an Ignition boot unit.
  Ignition also sets linger, unlimited memlock, and `ttm.pages_limit=48236800`
  (184 GiB GTT).
- LAN bind is rendered from `secrets/inventory.toml`; Gufo has no auth and a
  reverse proxy is deferred.

## Local DNS (toot primary; ivy backup deferred)

- **toot** runs Technitium DNS Server as a baked rootful system quadlet
  (`technitium.service`), published on the host IP as DNS/53 UDP+TCP and web
  console/API 5380. Persistent state lives at `/var/mnt/data/technitium`
  mounted to `/etc/dns:Z`; image is pinned by digest.
- Technitium's own config files are not meant for hand-editing and its
  `DNS_SERVER_*` env vars only initialize a fresh `/etc/dns`. The env file
  (server domain, admin password, recursion, forwarders, blocking + block
  lists) is rendered from `secrets/inventory.toml` `[technitium]`, with the
  admin password pulled from a Proton Pass item via `secrets/technitium.env`
  (a `pass://` reference rendered through `pass-cli run`, same pattern as
  `secrets/hf.env`); the local
  zone, host A/PTR records, and any later changes are configured once in the
  web console and persist on the data disk across reprovisions. Rebuild
  runbook: `hosts/toot/README.md`.
- Local zone: `home.arpa` (RFC 8375). Every inventory host is
  `<host>.home.arpa` with a reverse PTR. Filtering: OISD Small + StevenBlack
  hosts; upstream forwarders: Cloudflare. Router DNS order: toot, then ivy
  once configured, then Cloudflare.
- **ivy backup (deferred):** same pattern with
  `/var/mnt/models/technitium -> /etc/dns:Z`; configure the zone and records
  in its web console too (or copy toot's `/etc/dns` state) so local names and
  blocking survive toot being down. Not deployed yet; see
  `hosts/toot/README.md`.

## Pinned container images

External images are pinned by digest (`image:tag@sha256:...`) so builds are
reproducible and a moved tag cannot silently change what runs. Pinned refs live
in `hosts/ivy/quadlets/containers/*.container.j2` (Gufo runtime, legacy DS4),
`shared/toolbox/devel/Containerfile` (fedora-toolbox base + pinned release
binaries), `hosts/toot/toot.bu.j2` (uptime-kuma, technitium), and `just/coreos.just`
(butane / ignition-validate / coreos-installer fallbacks used when no local
binary exists).

To bump one: resolve the tag's current multi-arch index digest (registry API,
`skopeo inspect`, or `podman pull` then inspect the image), replace the
`@sha256:...` in the file, then re-run `just test` and `just check`. The Gufo
runtime digest is tracked in `hosts/ivy/model-registry.json` (`runtime.image`,
with `runtime.fallback_image`) and mirrored in the Gufo quadlets' `Image=`
lines. The ollama example quadlet still names a since-removed image; replace it
before use. Likewise `just/models.just` still names the removed
`docker.io/crazymax/hf-cli` image, so `just fetch` cannot pull until that image
is replaced; the token handling is already argv-safe.

## Private values (never in git)

| Value | Where it lives | Rendered by |
|---|---|---|
| IPs / DNS names | `secrets/inventory.toml` (gitignored) | `just build` (`.bu`), `just build-general`, `just sync` (quadlets), `just ip` |
| Wake-on-LAN MAC | `secrets/inventory.toml` (gitignored) | `just mac` (`power.just`) |
| Disk serials / `/dev/disk/by-id` paths | `secrets/inventory.toml` (gitignored) | `just build` (`.bu`, `install.env`), `just disk`, `just first-install` |
| HF token | Proton Pass item, referenced by `secrets/hf.env` | `just build ivy` → Ignition file on ivy |
| Technitium admin password (first start) | Proton Pass item, referenced by `secrets/technitium.env` (gitignored) | `just build toot` → Ignition env file |
| Technitium zones / records / settings | toot's `/var/mnt/data/technitium` (web console) | backup before wiping the data disk |
| Other secrets | `secrets/` (gitignored) | — |

Committed files carry no addresses, MACs, disk paths or tokens: `hosts/*/*.bu.j2`,
`shared/ignition/general.bu.j2`, `install.env.j2` and
`quadlets/**/*.container.j2` are templates, and the rendered `.bu` /
`install.env` / quadlets are gitignored artifacts. Rendering runs
`minijinja-cli` with `--strict`, so a missing value fails the build instead of
producing an empty string. Nothing is substituted on the host after `rsync`.

## Adding a host

1. `mkdir hosts/<host>` with a README describing hardware/OS/role.
2. If CoreOS: `<host>.bu.j2` + `install.env.j2` (for `INSTALL_DEV`) +
   `quadlets/`; else just `quadlets/`.
3. Add the host's `ip` (plus `wol_mac` / `disks.system` / `disks.models` /
   `disks.data` where relevant) to `inventory/inventory.toml.example` and
   `secrets/inventory.toml`.
4. `just build/validate/sync` as applicable; first install with the general
   Ignition, then `just reprovision <host>`.
