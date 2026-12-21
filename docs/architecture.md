# Architecture

## Hosts

| Host | Hardware | OS | Always on | Role |
|---|---|---|---|---|
| laptop | laptop | Fedora Atomic (COSMIC) | yes | interface, toolboxes, `just` driver |
| dataripper | desktop | TBD | no | burst dev environment (WoL) |
| toot | Lenovo M720q | Fedora CoreOS / uCoreOS | yes | network services |
| ivy | Framework Strix Halo | Fedora CoreOS | yes | AI inference only |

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
  `just serve-general` (`hosts.laptop.ip`, never `0.0.0.0`, LAN-only firewall
  rule). `just first-install <host>` prints the exact commands. The installed
  system has SSH access and `/etc/homelab/provisioning-stage` containing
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

- One `.container` per runtime/model in `hosts/ivy/quadlets/containers/`
  (`ds4.container`, `ollama.container`, …).
- **No `[Install]` section**: no model auto-starts at boot.
- `just serve ivy <model>` stops every known model unit, then starts the one
  requested. `just unserve ivy` unloads. `just logs ivy <model>` follows.
- Weights live on `/var/mnt/models/<dir>` (dedicated 2TB NVMe partition created
  by Ignition), mounted read-only into the container.
- KV caches live under `/var/home/core/.cache/<model>-kv` on the host.
- GPU: `/dev/kfd` + `/dev/dri` + `--group-add keep-groups` (Strix Halo ROCm).

## Private values (never in git)

| Value | Where it lives | Rendered by |
|---|---|---|
| IPs / DNS names | `secrets/inventory.toml` (gitignored) | `just build` (`.bu`), `just build-general`, `just sync` (quadlets), `just ip` |
| Wake-on-LAN MAC | `secrets/inventory.toml` (gitignored) | `just mac` (`power.just`) |
| Disk serials / `/dev/disk/by-id` paths | `secrets/inventory.toml` (gitignored) | `just build` (`.bu`, `install.env`), `just disk`, `just first-install` |
| HF token | Proton Pass item, referenced by `secrets/hf.env` | `just build ivy` → Ignition file on ivy |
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
3. Add the host's `ip` (plus `wol_mac` / `disks.system` / `disks.models` where
   relevant) to `inventory/inventory.toml.example` and `secrets/inventory.toml`.
4. `just build/validate/sync` as applicable; first install with the general
   Ignition, then `just reprovision <host>`.
