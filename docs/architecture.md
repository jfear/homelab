# Architecture

## Hosts

| Host | Hardware | OS | Always on | Role |
|---|---|---|---|---|
| laptop | laptop | Fedora Atomic (COSMIC) | yes | interface, toolboxes, `just` driver |
| dataripper | desktop | TBD | no | burst dev environment (WoL) |
| toot | Lenovo M720q | Fedora CoreOS / uCoreOS | yes | network services |
| ivy | Framework Strix Halo | Fedora CoreOS | yes | AI inference only |

## Two delivery channels

1. **Ignition (Butane)** — immutable boot-time facts. `hosts/<host>/<host>.bu` is
   the source; `just build` produces `<host>.ign` (gitignored). Ignition is
   first-boot provisioning: the config is applied when the host is installed or
   reprovisioned, not to a running host (see `docs/runbooks/reprovisioning.md`).
   Use it for users, keys, kernel args, filesystems, hostname, baked-in units.
2. **Quadlets** — services. `hosts/<host>/quadlets/` is rsynced to
   `~/.config/containers/systemd/` and `systemctl --user daemon-reload`-ed.
   Fast iteration, no reboot. `--delete` makes that remote directory
   repo-managed.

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

| Value | Where it lives |
|---|---|
| IPs / DNS names | `inventory/hosts.sh` (gitignored) |
| Wake-on-LAN MAC | `inventory/hosts.sh` (gitignored) |
| Disk serials / `/dev/disk/by-id` paths | `inventory/hosts.sh` (gitignored) |
| HF token | `~/.config/hf/token` on ivy |
| Other secrets | `secrets/` (gitignored) |

Committed quadlets use the `__LAN_IP__` placeholder for LAN binds; `just sync`
substitutes the real address on the host at deploy time. Committed `.bu` files
contain no secrets (public SSH keys are fine).

## Adding a host

1. `mkdir hosts/<host>` with a README describing hardware/OS/role.
2. If CoreOS: `<host>.bu` + `quadlets/`; else just `quadlets/`.
3. Add `HOST_<NAME>_IP` (and `_WOL_MAC` if not always-on) to
   `inventory/hosts.sh.example`.
4. `just build/validate/sync` as applicable.
