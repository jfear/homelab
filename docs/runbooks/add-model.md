# Runbook: add a model to ivy

## 1. Get the weights onto the models drive

### Official Gufo bundle (recommended for Gufo models)

```sh
just gufo-install ivy <gufo-model-id>   # e.g. deepseek41-q2, flash-next-q4
```

This runs `gufo model install` in the pinned official `gufo-runtime` image on
ivy, with `/var/mnt/models/gufo` mounted at `/models` (`GUFO_MODELS_DIR=/models`)
and `~/.config/hf/token` mounted read-only as `/token` when present. Default components
include the recommended DFlash2/DSpark drafter and BF16 vision projector; the
bundle lands in `/var/mnt/models/gufo/<model-id>/`.

Available official IDs include `deepseek41-q2` (Gorgon 192 GiB DeepSeek),
`flash-next-q4`, `qwen4-35b-a3b-q4`, `inkling-2-mini`, `qwen27-q4`, etc. See
the Gufo model docs for the current list. Gufo downloads are public, but the
token raises rate limits.

### Other layouts (DS4/cockpit/legacy)

```sh
just fetch <org/repo> <dir>                 # whole repo -> /var/mnt/models/<dir>
just fetch <org/repo> <dir> <file.gguf>     # one file
```

`just fetch` runs the HF CLI in a container on ivy and mounts
`~/.config/hf/token` as `/token` when present. Without a token, public repos
still work.

> **Currently unavailable:** `just/models.just` still references
> `docker.io/crazymax/hf-cli:latest`, which no longer exists on Docker Hub.
> Replace it with a pinned image/runner before relying on `just fetch`; the
> token handling is already argv-safe, and `gufo-install` is unaffected.

## 2. Register the model and create the quadlet

For a Gufo model, add an entry to `hosts/ivy/model-registry.json` (`models`):
alias, `unit`, `container`, `quadlet`, `port`, `served_model_name`, `exclusive`,
`budget_gib`, `cache_ram_gib`, and the `pi` metadata (id/name/context/vision).
Keep `budget_gib + cache_ram_gib + reserve_gib <= usable_gib`; DeepSeek stays
exclusive unless policy changes.

Copy a Gufo quadlet such as
`hosts/ivy/quadlets/containers/gufo-qwen4.container.j2` to
`<alias>.container.j2` (file stem = systemd unit name prefix) and change:

- `Image=` → pinned official `ghcr.io/gufo-org/toolboxes/gufo-runtime@sha256:...`
  digest (bump deliberately).
- `Volume=/var/mnt/models/gufo:/models:ro,z` (whole Gufo tree) and
  `Volume=/var/home/core/.local/state/gufo:/var/cache/gufo:rw,z`.
- `Exec=` → model ID (`--model <official-model-id>`), port,
  `--served-model-name`, context, DFlash2/MTP/DSpark and `--mmproj` paths
  printed by `gufo model install`, plus `--cache-ram-bytes` for paired models.
- `PublishPort={{ hosts[host].ip }}:<port>:<port>` — keep the template form;
  `just sync` renders the real address.
- Keep the official health/restart settings and leave out `[Install]`; models
  never auto-start.

For a non-Gufo/DS4 model, keep the DS4 layout and add/maintain its quadlet
explicitly; legacy DS4 remains `ds4.service`.

## 3. Deploy and serve

```sh
just sync ivy
just serve ivy <alias>              # or pair: just serve ivy <alias1> <alias2>
just logs ivy <alias>
```

`just serve` validates the budget/solo rules, starts the unit(s) and updates
local `~/.pi/agent/models.json`. Open `/model` in pi to reload it. Run
`just models-json ivy` if units were started/stopped directly.

## 4. If a second model must be loadable concurrently

Don't stack arbitrary containers on the GPU/RAM. Check the registry budget and
Gufo's measured peak memory; keep at most two text models and leave DeepSeek
solo. `just serve ivy <alias1> <alias2>` already stops all non-target units and
handles the pair. Measure `free -h` / `GPUActive` on ivy and update the registry
estimates after testing.
