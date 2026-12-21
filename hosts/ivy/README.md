# ivy — AI inference host

Framework Strix Halo, Fedora CoreOS. Only job: serve AI models. Always on, but
**only one model is loaded at a time** — models are switched, not stacked.

## Hardware facts baked into the Ignition config

- 2TB NVMe dedicated to weights: partition `models`, XFS, mounted at
  `/var/mnt/models` (`with_mount_unit: true`, so systemd mounts it at boot).
- Install target: system disk
  `nvme-<disk-model>_<disk-serial>_1`, rendered into `install.env` by
  `just build ivy` from `hosts.ivy.disks.system` in `secrets/inventory.toml`
  (gitignored). Never point `INSTALL_DEV` at the models disk.
- Boot layout: `/boot` is ext4 on `nvme0n1p3`; the ESP is `nvme0n1p2`
  (`EFI System`, normally unmounted) and is managed by the FCOS installer.
- Reprovisioning uses **kexec**, not ESP staging or firmware entries. The safety
  gate normalizes `INSTALL_DEV` and the inventory paths with `realpath -e`,
  requires a match with `disks.system`, and refuses a match with `disks.models`.
  Both sides come from the inventory, so a stale both-sides path passes
  equality; normalization catches aliases/symlinks. **Back up `/var/mnt/models`
  before the first ivy reprovision** and schedule a window (inference drops
  during the install). Keep physical/serial console access available — there is
  no firmware fallback after `kexec -e`.
- First install (blank disk) uses a stock live USB + general Ignition hosted
  from the laptop, followed by kexec with `ivy.ign`; see
  `docs/runbooks/initial-install.md`.
- Model dirs are created by Ignition: `ollama/ ds4/ gufo/ loom/`.
- Kernel args: `modprobe.blacklist=btusb`, `ttm.pages_limit=46137344`,
  `amd_iommu=off`.
- GPU access comes from `/dev/kfd` + `/dev/dri` with `--group-add keep-groups`.

## How models are served

Today this was manual: SSH in, `podman run` a Strix Halo toolbox image, pass
`-v /var/mnt/models/<dir>:/models:ro`. Quadlets now encode those exact
commands:

```
hosts/ivy/quadlets/containers/ds4.container.j2     # DeepSeek V4.1 Flash cockpit server
hosts/ivy/quadlets/containers/ollama.container.j2  # Ollama (example)
```

These are templates: `just sync ivy` renders them into
`artifacts/render/ivy/quadlets/` and rsyncs that tree.

Each model unit is a normal systemd unit with **no `[Install]` section**, so
nothing auto-starts at boot. Pick a model explicitly:

```sh
just sync ivy          # after editing any quadlet
just serve ivy ds4     # stop all model units, start ds4
just logs ivy ds4      # follow it
just unserve ivy       # unload
```

Adding a model = copy a quadlet, point `Image`/`Exec` at the new toolbox and
weights, then `just sync ivy`. See `docs/runbooks/add-model.md`.

## Notes / gotchas

- Weights are **read-only** in containers (`:ro`); KV cache goes to a host
  path (`/var/home/core/.cache/<model>-kv`), never into the repo.
- The LAN bind address is rendered from `secrets/inventory.toml`
  (`hosts.ivy.ip`) by `just sync`; nothing is substituted on the host after
  rsync.
- `hosts/ivy/ivy.bu.j2` also writes the Hugging Face token to
  `~/.config/hf/token` (mode `0400`, owner `core`). It comes from Proton Pass via
  `secrets/hf.env`; Ignition is first-boot only, so rotating it needs a
  reprovision.
- After a reboot no model is loaded: run `just serve ivy <model>` (or add a
  default via a systemd target later if that becomes annoying).
- `hf` downloads go to `/var/mnt/models/<dir>/` via `just fetch`.
