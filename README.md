# homelab

Infrastructure-as-code for my four-machine homelab. Each host is a top-level
directory; units shared between hosts live in `shared/`.

| Directory          | Hardware              | OS                          | Role                             | Always on |
| ------------------ | --------------------- | --------------------------- | -------------------------------- | --------- |
| `hosts/laptop/`     | laptop                | Fedora Atomic (COSMIC)      | my interface; dev toolboxes      | yes       |
| `hosts/dataripper/` | desktop (powerful)    | Fedora CoreOS               | burst/headless dev environment   | **no**    |
| `hosts/toot/`       | Lenovo M720q          | Fedora CoreOS / uCoreOS     | network services                 | yes       |
| `hosts/ivy/`        | Framework Strix Halo  | Fedora CoreOS               | AI inference only                | yes       |

## Layout

```
.
├── minijinja.toml      # render config: strict, trim-blocks, no autoescape
├── justfile            # entry point; recipes live in just/
├── just/               # inventory, coreos (butane→ignition, first-install, kexec reprovision), services, models, power, toolbox
├── scripts/            # ivy model-registry helper (alias/unit resolution, pi models.json render)
├── inventory/          # *.example files + query/ templates (committed)
├── secrets/            # inventory.toml + hf.env — real values (gitignored)
├── shared/
│   ├── quadlets/       # units used by more than one host
│   ├── ignition/       # general.bu.j2: hostless Ignition for first install
│   └── toolbox/        # devel/ Containerfile + bootstrap.sh (shared dev image)
├── hosts/
│   ├── ivy/            # AI inference: one quadlet per model, switched on demand
│   ├── toot/           # always-on services
│   ├── dataripper/     # burst dev environment (wake on demand)
│   └── laptop/         # dev interface; adopts the shared devel toolbox
└── docs/               # architecture, runbooks
```

Each host directory contains exactly what ships to it:

- `<host>.bu.j2` — Butane template. `just build <host>` renders it to
  `<host>.bu`, then produces `<host>.ign`; both are gitignored artifacts.
- `install.env.j2` — install target template (`INSTALL_DEV`), rendered to
  `install.env` by the same command (when present).
- `quadlets/` — Podman Quadlet templates (`*.container.j2`). `just sync <host>`
  renders them into `artifacts/render/<host>/` and rsyncs that tree to
  `~/.config/containers/systemd`. This is the fast, iterative channel: no
  reimage, no reboot.

Two delivery channels, on purpose:

1. **Ignition (Butane)** — boot-time, immutable facts: users, SSH keys, kernel
   args, filesystems, baked-in systemd units. `just build/validate` produces
   `<host>.ign`; it takes effect only at install/reprovision time, not on a
   running host (see `docs/runbooks/`). The hostless general Ignition
   (`shared/ignition/general.bu.j2`) is built by `just build-general` for first
   install.
2. **Quadlets** — services and containers. `just sync` then `systemctl --user`.

## Provisioning

**First install (physical, once per machine):** boot a stock Fedora CoreOS live
USB and install with the general Ignition served from the laptop, then apply the
host-specific Ignition via kexec.

```sh
just build-general              # artifacts/general/general.ign (SSH keys + marker only)
just serve-general 8000         # binds hosts.laptop.ip; LAN-only firewall rule printed
just first-install <host>       # prints the exact live-USB install commands
# On the live console: coreos-installer install <INSTALL_DEV> --ignition-url ... --insecure-ignition
just reprovision <host>         # kexec -> host Ignition -> verify
```

See `docs/runbooks/initial-install.md`. The custom `live-iso` recipe (stock live
ISO + `--live-ignition` for live SSH) is deferred; console install is sufficient.

`just serve-general` binds `hosts.laptop.ip` (never `0.0.0.0`) and prints a
LAN-only *runtime* firewall rule (lost on reboot/reload by design). The
first-install fetch is plain HTTP with `--insecure-ignition`, so keep the
serving laptop and the target on a trusted LAN.

**Routine reprovision (remote):**

```sh
just reprovision <host> [service]   # kexec + embedded rootfs + host Ignition
just verify <host> [service]        # hostname, units, service, boot entry, kexec, marker
```

`reprovision` boots a fresh FCOS live kernel from the running host via kexec,
with the host Ignition and install device baked into an embedded-rootfs initrd.
No ESP staging, no boot-variable changes, no DHCP/TFTP/HTTP boot server, and no
NIC driver table dependency. **Console access (physical or serial) is mandatory**
for every kexec run. Artifact caches live under gitignored `artifacts/`
(~930 MiB pxe kernel/initramfs/rootfs + ~1 GiB per host initrd); purge them with
`just clean-artifacts`. See `docs/runbooks/reprovisioning.md`.

## Quickstart

Requires on the laptop: `just`, `minijinja-cli` (renders the `*.j2` templates),
`just` recipes use local or container tools for `butane`, `ignition-validate`,
and `coreos-installer`, plus `podman` (build/validate/download/fetch run as
containers when no local binary exists), `rsync`, `ssh`, `wol` (Fedora Wake-on-
LAN tool, for dataripper), and `pass-cli` (Proton Pass; supplies ivy's Hugging
Face token).

```sh
# once: renderer + vault access
# minijinja-cli (renders the *.j2 templates): pinned crate on crates.io;
# `just bootstrap-toolbox` installs it (with the other user tools) into
# shared ~/.cargo/bin via cargo, or install it manually with:
#   cargo install --locked --version 3.1.0 minijinja-cli
pass-cli login   # interactive; never put an expanded --pat token on a command line

# once: private values (addresses, MACs, disk ids; Proton Pass reference)
cp inventory/inventory.toml.example secrets/inventory.toml
cp inventory/hf.env.example secrets/hf.env

just build ivy                                     # ivy.bu.j2 -> ivy.bu -> ivy.ign
just validate ivy
just build-general                                 # general Ignition for first install
just sync ivy                                      # render + push quadlets
just sync ivy --dry-run                            # preview quadlet changes
just serve ivy deepseek-v41                        # solo Gufo DeepSeek Q2
just serve ivy qwen38-flash qwen4                  # allowed pair (implementation + review)
just serve ivy ds4                                 # legacy DS4 single unit (fire-and-forget)
just model-ps ivy                                 # what is loaded now, and the memory it costs
just models-json ivy                              # refresh pi models.json from active units
just pi-push dataripper                           # push providers.ivy to a pi client (auto on serve)
just push-image dataripper                        # ship the devel toolbox image to a host
DETACH=1 just bootstrap-remote dataripper         # bootstrap that host's user state (cold run)
just test                                          # unit-test the registry helper
just check                                         # static repo consistency checks
```

`just ip <host>`, `just mac <host>`, and `just disk <host> system|models` print
single inventory values, so recipes never parse TOML themselves.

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
- Built `.ign`, `.bu`, `install.env`, rendered quadlets, and `artifacts/`
  caches — all gitignored artifacts.
- `.agent-work/` (agent plans, reviews, research notes) — ignored by the repo
  `.gitignore`; some notes reference hardware details and must stay local.

Fine to commit: public SSH keys, hardware model names, hostnames, kernel args,
and the model names/flags — these make the repo reproducible.

Before pushing to a new remote or making the repo public:

- Run `git fsck --unreachable`. If anything sensitive is unreachable, prune it
  with `git reflog expire --expire=now --all && git gc --prune=now`.
- Keep the `LICENSE` (MIT) and this rules section up to date.

This project is MIT licensed — see `LICENSE`.
