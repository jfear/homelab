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
├── minijinja.toml      # render config: strict, trim-blocks, no autoescape
├── justfile            # entry point; recipes live in just/
├── just/               # inventory, coreos (butane→ignition), services, models, power
├── inventory/          # *.example files + query/ templates (committed)
├── secrets/            # inventory.toml + hf.env — real values (gitignored)
├── shared/quadlets/   # units used by more than one host
├── hosts/
│   ├── ivy/           # AI inference: one quadlet per model, switched on demand
│   ├── toot/          # always-on services
│   ├── dataripper/    # burst dev environment (wake on demand)
│   └── laptop/        # toolbox images for development
└── docs/              # architecture + runbooks
```

Each host directory contains exactly what ships to it:

- `<host>.bu.j2` — Butane template. `just build <host>` renders it to
  `<host>.bu`, then produces `<host>.ign`; both are gitignored artifacts.
- `install.env.j2` — install target template, rendered to `install.env` by the
  same command (when present).
- `quadlets/` — Podman Quadlet templates (`*.container.j2`). `just sync <host>`
  renders them into `artifacts/render/<host>/` and rsyncs that tree to
  `~/.config/containers/systemd`. This is the fast, iterative channel: no
  reimage, no reboot.

Two delivery channels, on purpose:

1. **Ignition (Butane)** — boot-time, immutable facts: users, SSH keys, kernel
   args, filesystems, baked-in systemd units. `just build/validate` produces
   `<host>.ign`; it takes effect only at install/reprovision time, not on a
   running host (see `docs/runbooks/reprovisioning.md`).
2. **Quadlets** — services and containers. `just sync` then `systemctl --user`.

## Quickstart

Requires on the laptop: `just`, `podman` (build/validate/fetch run Butane, the
Ignition validator, and the HF CLI as containers), `rsync`, `ssh`, `wakeonlan`
(for dataripper), `minijinja-cli` (renders the `*.j2` templates), and
`pass-cli` (Proton Pass; supplies ivy's Hugging Face token).

```sh
# once: renderer + vault access
curl -sSfL https://github.com/mitsuhiko/minijinja/releases/latest/download/minijinja-cli-installer.sh | sh
pass-cli login --pat "$PROTON_PASS_PERSONAL_ACCESS_TOKEN"

# once: private values (addresses, MACs, disk ids; Proton Pass reference)
cp inventory/inventory.toml.example secrets/inventory.toml
cp inventory/hf.env.example secrets/hf.env

just build ivy                                     # ivy.bu.j2 -> ivy.bu -> ivy.ign
just validate ivy
just sync ivy                                      # render + push quadlets
just serve ivy ds4                                 # load DeepSeek, unload others
```

`just ip <host>` and `just mac <host>` print a single inventory value, so the
recipes never parse TOML themselves.

## Public repo rules

This repo is public. Never commit:

- Real IP addresses, internal DNS names, or Wake-on-LAN MACs — they belong in
  `secrets/inventory.toml` (gitignored). Committed quadlet templates bind to
  `{{ hosts[host].ip }}`; `just sync` renders the real address into the
  deployed unit, so it never reaches git and nothing is substituted on the
  host after rsync.
- Disk serials and `/dev/disk/by-id/` device paths — they identify specific
  hardware. Committed templates contain no device paths; the real values live
  in `secrets/inventory.toml` and are rendered at build time.
- API keys / HF tokens — ivy's Hugging Face token lives in Proton Pass and is
  referenced by `secrets/hf.env` (a `pass://` URI, not the token). `just build
  ivy` bakes it into the Ignition config, which writes it to
  `~/.config/hf/token` on ivy at first boot.
- Built `.ign`, `.bu`, `install.env`, and rendered quadlets — all artifacts.

Fine to commit: public SSH keys, hardware model names, hostnames, kernel args,
and the model names/flags — these make the repo reproducible.
