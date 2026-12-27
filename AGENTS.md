# homelab

Infrastructure-as-code for a four-machine Fedora CoreOS homelab using
Butane/Ignition, Podman quadlets, and just. Start with `README.md` and
`docs/architecture.md`; run `just --list` for every recipe.

## Layout

- `hosts/<host>/` — per-host Ignition template (`<host>.bu.j2`), optional
  `install.env.j2`, `quadlets/` (render + sync channel), README.
- `shared/` — quadlets/ignition/toolbox common to hosts (`toolbox/devel/`
  Containerfile + bootstrap.sh: the shared dev toolbox image).
- `just/` — recipes (`inventory`, `coreos`, `services`, `models`, `power`,
  `toolbox`, `checks`); entry point `justfile`.
- `scripts/` — `ivy_models.py` (registry/alias/unit resolution, models.json
  render), `check_repo.py` (static consistency).
- `inventory/` — committed `*.example` templates and query templates;
  `secrets/` holds real values and is gitignored.
- `docs/` — architecture and runbooks (`add-model`, `swap-model`,
  `reprovisioning`, `initial-install`).
- `tests/` — stdlib `unittest` for `scripts/ivy_models.py`.


## Commands

- `just test` — unit tests; `just check` — static consistency checks. Both run
  without secrets/network; run them after changes.
- `just build <host>`, `just validate <host>` — render/validate Butane →
  Ignition (`*.bu`/`*.ign` are gitignored artifacts).
- `just sync <host> [--dry-run]` — render quadlets to
  `~/.config/containers/systemd` and reload.
- `just serve <host> <alias...>`, `just unserve ivy`, `just models-json ivy`
  (`just pi-reload`), `just logs ivy <alias>`, `just model-ps [host]`
  (loaded models + memory), `just status <host>`,
  `just wake/off <host>`.
- `just unserve-model ivy <alias>` — stop one model or companion; `just serve`
  never stops companions.
- `just reprovision <host>` / `just verify <host>` — **console access is
  mandatory** (kexec has no firmware fallback).
- `just first-install <host>`, `just build-general`, `just serve-general`.
- `just build-toolbox` / `just check-toolbox` / `just bootstrap-toolbox` —
  build, smoke-check, and bootstrap the shared devel toolbox image.
- `just pi-push [client] [host]` — push the rendered `providers.ivy` into a pi
  client's `~/.pi/agent/models.json` (idempotent). `serve`, `unserve` and
  `models-json` fan out to `PI_CLIENTS` (default `dataripper`) and skip hosts
  that are offline; the client's own providers survive the merge.
- `just bootstrap-remote <host>` — same bootstrap on a remote host over ssh
  (pipes `bootstrap.sh` on stdin; `DETACH=1` runs it detached logging to
  `~/Scratch/bootstrap.log`).
- `just clean-artifacts` — purge cached pxe/kexec/iso artifacts.

## Conventions and traps

- Secrets are gitignored (`secrets/inventory.toml`, `secrets/hf.env`,
  `secrets/technitium.env`); only `*.example` files are committed. Vault-backed
  renders use `pass://` references (`ENV.HF_TOKEN`, `ENV.DNS_ADMIN_PASSWORD`). Use `pass-cli` (Proton Pass) and never put
  expanded tokens in argv.
- Rendered files (`*.bu`, `*.ign`, `hosts/*/install.env`, `artifacts/`,
  `inventory/hosts.sh`) are gitignored; do not commit them.
- Pin external container images by digest (`image:tag@sha256:...`); update
  pinned digests deliberately and re-run `just test`/`just check`.
- Ignition is install/reprovision-time only; quadlets are the live channel.
  AI model units intentionally have no `[Install]` section.
- Ivy model rules: `deepseek41-q2` is exclusive; at most two other text models
  may run together. Prefer `just serve ivy` (validates the set, blocks on
  `/ready`, refreshes `~/.pi/agent/models.json`).
- Companion models (`asr` :18084, `embedding` :18085, `rerank` :18086) run
  beside text models in Gufo per-task slots: outside the two-text-model cap,
  one per task, never stopped by `just serve`, never in `models.json`, but
  their memory counts against the budget. See `docs/runbooks/add-model.md`.
- `.agent-work/` is untracked; keep plans/reviews there.
- Known deferred issue: `just fetch` still points at the removed
  `docker.io/crazymax/hf-cli` image and cannot pull until replaced.
