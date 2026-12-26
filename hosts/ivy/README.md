# ivy — AI inference host

Framework Strix/Gorgon Halo class (`gfx1151`), Fedora CoreOS. Only job: serve
AI models. Official Gufo bundles can run solo or in pairs; DeepSeek V4.1 Flash
is exclusive because it fills the machine.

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
- `core` is added to groups `video` and `render` by an Ignition oneshot that
  copies the system-group definitions from `/usr/lib/group` into `/etc/group`
  before running `usermod` (FCOS nss-altfiles workaround, coreos/butane#411).
  GPU access comes from `/dev/kfd` + `/dev/dri` with `GroupAdd=keep-groups`
  (rootless Podman/crun), with the SELinux `container_use_devices` boolean
  enabled at boot by another Ignition oneshot before user sessions start.
- Kernel args: `modprobe.blacklist=btusb`, `ttm.pages_limit=48236800`
  (184 GiB GTT on this 188 GiB `MemTotal`; `amdgpu.gttsize` is deprecated and
  omitted), `amd_iommu=off`.
- Ignition enables lingering for `core` (`/var/lib/systemd/linger/core`) and
  unlimited locked memory (`/etc/security/limits.d/99-gufo.conf` +
  `/etc/systemd/user.conf.d/90-homelab.conf`) so rootless quadlets survive
  logout/reboot and Gufo can keep unified-memory buffers pinned.
- Ignition creates `/var/home/core/.local/state/gufo` for Gufo's persistent
  XDG state (`--cache-disk` and GGUF digest cache), plus the legacy
  `/var/home/core/.cache/ds4-kv` for DS4.

## How models are served

Models run as Podman Quadlets rendered from `hosts/ivy/quadlets/containers/`
and synced with `just sync ivy` to `~/.config/containers/systemd/`. The Gufo
model units use the official `ghcr.io/gufo-org/toolboxes/gufo-runtime` image
pinned by digest (0.44.0), mount `/var/mnt/models/gufo` read-only and
`~/.local/state/gufo` read-write, and use the official Quadlet health/restart
pattern (`/ready`, `Notify=healthy`, `HealthOnFailure=stop`).

```
hosts/ivy/quadlets/containers/gufo-deepseek-v41.container.j2  # deepseek41-q2, :18080
hosts/ivy/quadlets/containers/gufo-qwen38-flash.container.j2  # flash-next-q4, :18081
hosts/ivy/quadlets/containers/gufo-qwen4.container.j2         # qwen4-35b-a3b-q4, :18082
hosts/ivy/quadlets/containers/gufo-inkling.container.j2       # inkling-2-mini, :18083
hosts/ivy/quadlets/containers/gufo-asr.container.j2           # qwen3-asr (companion), :18084
hosts/ivy/quadlets/containers/gufo-embedding.container.j2     # embeddinggemma-2 (companion), :18085
hosts/ivy/quadlets/containers/gufo-rerank.container.j2        # qwen3-reranker-0.6b (companion), :18086
hosts/ivy/quadlets/containers/ds4.container.j2                # legacy DS4, :8000
hosts/ivy/quadlets/containers/ollama.container.j2             # Ollama (example)
```

`hosts/ivy/model-registry.json` is the source of model aliases, ports, pi
metadata, stop-list units and memory/pairing rules. Each model unit has **no
`[Install]` section**, so nothing auto-starts at boot.

```sh
just sync ivy                       # after editing quadlets
just serve ivy deepseek-v41         # solo planning model
just serve ivy qwen38-flash qwen4   # implementation + review pair
just serve ivy asr                  # start the ASR companion (text model untouched)
just serve ivy ds4                  # legacy single DS4 unit
just logs ivy qwen4                 # alias resolves to the unit
just models-json ivy                # refresh pi models.json from active units
just unserve-model ivy asr          # stop one model/companion
just unserve ivy                    # unload all models and companions
```

DeepSeek is exclusive; at most two other text models run together under the
memory budget in the registry. **Companions** (`asr`, `embedding`, `rerank`;
`"companion": true` in the registry) follow Gufo's per-task slots: they don't
count against the two-text-model cap, one entry per task may run, they are
never stopped by `just serve` of other models, they never enter pi
`models.json`, and their memory counts against the budget alongside whatever
is served (plan learns the resident set from active units). Stop them with
`just unserve-model` or `just unserve`.

`just serve` validates the set before stopping
anything, stops non-target text units (including legacy DS4) unless the
request is companion-only, and starts the
targets. For managed Gufo models it waits for `/ready` and updates local
`~/.pi/agent/models.json` (`providers.ivy`, active models only, per-model
fixed `baseUrl`); the legacy `ds4` path is fire-and-forget (no `/ready` gate,
never added to `providers.ivy`, `ivy-ds4` unchanged; any stale managed
`providers.ivy` entry is cleared). Opening `/model` in pi reloads that file.

Adding a model: install the official Gufo bundle with
`just gufo-install ivy <model-id>` (or `just fetch` for other layouts once its
HF CLI image is replaced; see `docs/runbooks/add-model.md`), add its
entry to `hosts/ivy/model-registry.json`, create the quadlet, `just sync ivy`,
and `just serve ivy <alias>`. See `docs/runbooks/add-model.md`.

## Notes / gotchas

- Weights are **read-only** in containers; Gufo's cache/state lives under
  `/var/home/core/.local/state/gufo`, DS4 KV cache under
  `/var/home/core/.cache/ds4-kv`, never in the repo.
- The LAN bind address is rendered from `secrets/inventory.toml`
  (`hosts.ivy.ip`) by `just sync`; nothing is substituted on the host after
  rsync. Gufo has no authentication; this is trusted-LAN exposure (a reverse
  proxy is deferred).
- `hosts/ivy/ivy.bu.j2` writes the Hugging Face token to
  `~/.config/hf/token` (mode `0400`, owner `core`). It comes from Proton Pass
  via `secrets/hf.env`; Ignition is first-boot only, so rotating it needs a
  reprovision. `just fetch` and `just gufo-install` mount it read-only into
  their containers.
- DS4 models/weights are kept for models not available in Gufo; clean up DS4
  only in a later pass after Gufo is reprovisioned and verified.
- After a reboot no model is loaded: run `just serve ivy <alias...>`.
