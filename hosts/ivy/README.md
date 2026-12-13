# ivy — AI inference host

Framework Strix Halo, Fedora CoreOS. Only job: serve AI models. Always on, but
**only one model is loaded at a time** — models are switched, not stacked.

## Hardware facts baked into the Ignition config

- 2TB NVMe dedicated to weights: partition `models`, XFS, mounted at
  `/var/mnt/models` (`with_mount_unit: true`, so systemd mounts it at boot).
- Install target: system disk
  `nvme-<disk-model>_<disk-serial>_1`, recorded in `install.env` (real value
  from `inventory/hosts.sh`, gitignored). Never point `INSTALL_DEV` at the
  models disk.
- Boot layout: `/boot` is ext4 on `nvme0n1p3`; the ESP is `nvme0n1p2`
  (`EFI System`, normally unmounted). Mount p2 to copy iPXE; entries use p2.
- Model dirs are created by Ignition: `ollama/ ds4/ gufo/ loom/`.
- Kernel args: `modprobe.blacklist=btusb`, `ttm.pages_limit=46137344`,
  `amd_iommu=off`.
- GPU access comes from `/dev/kfd` + `/dev/dri` with `--group-add keep-groups`.

## How models are served

Today this was manual: SSH in, `podman run` a Strix Halo toolbox image, pass
`-v /var/mnt/models/<dir>:/models:ro`. Quadlets now encode those exact
commands:

```
hosts/ivy/quadlets/containers/ds4.container     # DeepSeek V4.1 Flash cockpit server
hosts/ivy/quadlets/containers/ollama.container  # Ollama (example)
```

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
- The LAN bind address is the `__LAN_IP__` placeholder in committed quadlets;
  `just sync` substitutes the real address from `inventory/hosts.sh`.
- After a reboot no model is loaded: run `just serve ivy <model>` (or add a
  default via a systemd target later if that becomes annoying).
- `hf` downloads go to `/var/mnt/models/<dir>/` via `just fetch`.
