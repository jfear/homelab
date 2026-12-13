# homelab

Infrastructure-as-code for my four-machine homelab. Each host is a top-level
directory; units shared between hosts live in `shared/`.

| Directory          | Hardware              | OS                          | Role                             | Always on |
| ------------------ | --------------------- | --------------------------- | -------------------------------- | --------- |
| `hosts/laptop/`     | laptop                | Fedora Atomic (COSMIC)      | my interface; dev toolboxes      | yes       |
| `hosts/dataripper/` | desktop (powerful)    | TBD                         | burst/headless dev environment   | **no**    |
| `hosts/toot/`       | Lenovo M720q          | Fedora CoreOS / uCoreOS     | network services                 | yes       |
| `hosts/ivy/`        | Framework Strix Halo  | Fedora CoreOS               | AI inference only                | yes       |

## Layout

```
.
├── justfile            # entry point; recipes live in just/
├── just/               # coreos (butane→ignition), services, models, power
├── inventory/         # hosts.sh (gitignored) + hosts.sh.example
├── shared/quadlets/   # units used by more than one host
├── hosts/
│   ├── ivy/           # AI inference: one quadlet per model, switched on demand
│   ├── toot/          # always-on services
│   ├── dataripper/    # burst dev environment (wake on demand)
│   └── laptop/        # toolbox images for development
└── docs/              # architecture + runbooks
```

Each host directory contains exactly what ships to it:

- `<host>.bu` — Butane source. `just build <host>` produces `<host>.ign`
  (gitignored; never commit built Ignition).
- `quadlets/` — Podman Quadlet units, rsynced to
  `~/.config/containers/systemd` with `just sync <host>`. This is the fast,
  iterative channel: no reimage, no reboot.

Two delivery channels, on purpose:

1. **Ignition (Butane)** — boot-time, immutable facts: users, SSH keys, kernel
   args, filesystems, baked-in systemd units. `just build/validate` produces
   `<host>.ign`; it takes effect only at install/reprovision time, not on a
   running host (see `docs/runbooks/reprovisioning.md`).
2. **Quadlets** — services and containers. `just sync` then `systemctl --user`.

## Quickstart

Requires on the laptop: `just`, `podman` (build/validate/fetch run Butane, the
Ignition validator, and the HF CLI as containers), `rsync`, `ssh`, and
`wakeonlan` (for dataripper).

```sh
cp inventory/hosts.sh.example inventory/hosts.sh   # fill in real addresses/MACs
just build ivy                                     # hosts/ivy/ivy.bu -> hosts/ivy/ivy.ign
just validate ivy
just sync ivy                                      # push quadlets
just serve ivy ds4                                 # load DeepSeek, unload others
```

## Public repo rules

This repo is public. Never commit:

- Real IP addresses, internal DNS names, or Wake-on-LAN MACs — they belong in
  `inventory/hosts.sh` (gitignored). Quadlets use the `__LAN_IP__` placeholder,
  which `just sync` fills in from the inventory at deploy time.
- Disk serials and `/dev/disk/by-id/` device paths — they identify specific
  hardware. Committed files use placeholders such as
  `INSTALL_DEV=/dev/disk/by-id/<disk-serial>` or `__DISK_SERIAL__`, and the real
  values live in the gitignored inventory.
- API keys / HF tokens — keep them on the host (`~/.config/hf/token` on ivy) or
  in `secrets/` (gitignored).
- Built `.ign` files.

Fine to commit: public SSH keys, hardware model names, hostnames, kernel args,
and the model names/flags — these make the repo reproducible.
