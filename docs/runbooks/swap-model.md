# Runbook: swap the loaded model(s) on ivy

Ivy runs official Gufo model quadlets on demand. DeepSeek is exclusive; other
text models may run in pairs within the memory budget recorded in
`hosts/ivy/model-registry.json`. The legacy DS4 unit remains available as
`ds4`.

| Alias | Unit | Port | Official Gufo model | Memory |
| --- | --- | ---: | --- | --- |
| `deepseek-v41` | `gufo-deepseek-v41.service` | 18080 | `deepseek41-q2` (`UD-Q2_K_XL`) | exclusive (~156 GiB) |
| `qwen38-flash` | `gufo-qwen38-flash.service` | 18081 | `flash-next-q4` | ~104 GiB + 12 GiB cache |
| `qwen4` | `gufo-qwen4.service` | 18082 | `qwen4-35b-a3b-q4` | ~44 GiB + 8 GiB cache |
| `inkling` | `gufo-inkling.service` | 18083 | `inkling-2-mini` | ~36 GiB + 8 GiB cache |
| `ds4` | `ds4.service` | 8000 | legacy DS4 | exclusive |

Snapshot — `hosts/ivy/model-registry.json` is the source of truth.

```sh
just sync ivy                       # if quadlets/registry changed since last deploy
just serve ivy deepseek-v41         # solo (e.g. planning)
just serve ivy qwen38-flash qwen4   # allowed pair (implementation + review)
just logs ivy qwen4                 # alias-aware journalctl -f
just models-json ivy                # refresh pi models.json from actual active units
just unserve ivy                    # unload everything
```

`just serve` validates the alias set and memory budget **before** stopping
anything. It then stops non-target units (including legacy `ds4.service` and
the other legacy stop units) and starts the targets.

For **managed Gufo models**, `systemctl --user start` blocks until `/ready`
through `Notify=healthy`; `just serve` then checks `/ready` and `/v1/models`
and rewrites local `~/.pi/agent/models.json` (`providers.ivy`, active managed
models only). The legacy **`ds4`** path is fire-and-forget: no `/ready` gate,
it is never added to `providers.ivy`, and the existing `ivy-ds4` provider stays
available and unchanged. Any stale managed `providers.ivy` entry is cleared
when switching to legacy DS4.

Notes:

- Stop-first means a switch is a brief outage; if a target fails to start the
  previous model stays stopped. Fix the cause (`just logs ivy <alias>`,
  `systemctl --user reset-failed <unit>` if start-limit latched) and retry.
- Opening `/model` in pi reloads `~/.pi/agent/models.json`; no pi restart is
  needed. Existing chat sessions keep their old model until switched.
- Pi clients on other machines (dataripper) get a copy: `serve`, `unserve` and
  `models-json` push `providers.ivy` to every host in `PI_CLIENTS` (default
  `dataripper`) and skip ones that are offline. `just pi-push dataripper` does
  the same step by hand.
- `just serve ivy deepseek-v41 qwen4` is rejected (exclusive) and three models
  are rejected (`max_models = 2`) without starting anything.
- Check what's active:

```sh
ssh core@<ivy-ip> 'systemctl --user list-units --state=active --plain --no-legend | grep -E "gufo-|ds4|ollama"'
```

- After rebooting ivy nothing is loaded. Run `just serve ivy <alias...>`.
- Endpoints bind to the LAN address rendered by `just sync` from
  `secrets/inventory.toml` (`hosts.ivy.ip`): `http://<ivy-ip>:<port>/v1`.
  Gufo has no authentication; this is trusted-LAN exposure.
- Official Gufo model downloads use `just gufo-install ivy <model-id>` into
  `/var/mnt/models/gufo/<model-id>/`; token comes from `~/.config/hf/token`
  (Ignition from `secrets/hf.env`).
