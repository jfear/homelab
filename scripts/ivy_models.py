#!/usr/bin/env python3
"""Model registry helpers for ivy's Gufo quadlets and pi models.json.

Reads hosts/ivy/model-registry.json, validates solo/pair memory policy, maps
aliases to systemd units, and generates the managed `providers.ivy` fragment
in the local ~/.pi/agent/models.json without touching unrelated providers.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import tempfile
from pathlib import Path


def fail(message: str, code: int = 2) -> None:
    print(f"error: {message}", file=sys.stderr)
    raise SystemExit(code)


def load_json(path: Path, *, missing_ok: bool = False) -> dict:
    if not path.exists():
        if missing_ok:
            return {}
        fail(f"missing file: {path}")
    try:
        data = json.loads(path.read_text())
    except (OSError, json.JSONDecodeError) as error:
        fail(f"cannot read {path}: {error}")
    if not isinstance(data, dict):
        fail(f"{path} must contain a JSON object")
    return data


def load_registry(path: Path) -> dict:
    registry = load_json(path)
    models = registry.get("models")
    if not isinstance(models, dict) or not models:
        fail(f"{path}: models must be a non-empty object")
    return registry


def managed_units(registry: dict) -> list[str]:
    units = []
    for model in registry["models"].values():
        unit = model.get("unit")
        if unit:
            units.append(str(unit))
    return units


def legacy_stop_units(registry: dict) -> list[str]:
    legacy = registry.get("legacy", {})
    return [str(unit) for unit in legacy.get("stop_units", [])]


def legacy_aliases(registry: dict) -> dict[str, str]:
    legacy = registry.get("legacy", {})
    aliases = legacy.get("aliases", {})
    return {str(k): str(v) for k, v in aliases.items()}


def resolve_model_alias(registry: dict, alias: str) -> tuple[str, dict]:
    models = registry["models"]
    if alias in models:
        return alias, models[alias]
    for key, model in models.items():
        unit = str(model.get("unit", ""))
        if alias in {unit, unit.removesuffix(".service"), key, key.removesuffix(".service")}:
            return key, model
    known = ", ".join(sorted(models) + sorted(legacy_aliases(registry)))
    fail(f"unknown model alias '{alias}' (known: {known})")


def validate_active(registry: dict, active: list[str]) -> list[tuple[str, dict]]:
    if not active:
        fail("no active model aliases given")
    if len(set(active)) != len(active):
        fail("model aliases must not repeat")
    models = registry["models"]

    legacy = legacy_aliases(registry)
    if any(alias in legacy for alias in active):
        if len(active) != 1:
            fail("legacy model aliases must run alone")
        fail(f"'{active[0]}' is a legacy unit; use the legacy single-model path")

    resolved = [resolve_model_alias(registry, alias) for alias in active]

    budget = registry.get("budget", {})
    usable = float(budget.get("usable_gib", 188))
    reserve = float(budget.get("reserve_gib", 12))
    max_models = int(budget.get("max_models", 2))

    if len(resolved) > max_models:
        fail(f"at most {max_models} text models may run together; requested {len(resolved)}")
    if len(resolved) > 1 and any(model.get("exclusive") for _, model in resolved):
        exclusive = ", ".join(key for key, model in resolved if model.get("exclusive"))
        fail(f"exclusive model(s) must run alone: {exclusive}")

    total = sum(float(model.get("budget_gib", 0)) + float(model.get("cache_ram_gib", 0))
                for _, model in resolved)
    if total + reserve > usable:
        detail = ", ".join(
            f"{key}={model.get('budget_gib', 0)}+{model.get('cache_ram_gib', 0)} GiB"
            for key, model in resolved
        )
        fail(
            f"memory budget exceeded: {detail} = {total:g} GiB + "
            f"{reserve:g} GiB reserve > {usable:g} GiB usable"
        )
    return resolved


def model_entry(model: dict, host: str) -> dict:
    pi = model.get("pi", {})
    port = int(model["port"])
    entry = {
        "id": pi.get("id", model["served_model_name"]),
        "name": pi.get("name", model.get("label", model["served_model_name"])),
        "baseUrl": f"http://{host}:{port}/v1",
        "reasoning": bool(pi.get("reasoning", True)),
        "contextWindow": int(pi.get("contextWindow", 262144)),
        "maxTokens": int(pi.get("maxTokens", 32768)),
    }
    if pi.get("input"):
        entry["input"] = list(pi["input"])
    return entry


def render_provider(registry: dict, active: list[str], host: str) -> dict:
    provider_cfg = registry.get("provider", {})
    provider_id = str(provider_cfg.get("id", "ivy"))
    resolved = validate_active(registry, active) if active else []
    entries = [model_entry(model, host) for _, model in resolved]
    provider = {
        "name": provider_cfg.get("name", provider_id),
        "baseUrl": entries[0]["baseUrl"],
        "api": provider_cfg.get("api", "openai-completions"),
        "apiKey": provider_cfg.get("apiKey", "unused"),
    }
    if provider_cfg.get("compat"):
        provider["compat"] = dict(provider_cfg["compat"])
    provider["models"] = entries
    return provider


def write_atomic(path: Path, data: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    payload = json.dumps(data, indent=2) + "\n"
    fd, tmp = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w") as handle:
            handle.write(payload)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def cmd_plan(args: argparse.Namespace) -> int:
    registry = load_registry(args.registry)
    active = list(args.active)
    if not active:
        fail("specify at least one model alias")
    if len(set(active)) != len(active):
        fail("model aliases must not repeat")

    all_managed = managed_units(registry)
    all_legacy_stop = legacy_stop_units(registry)
    legacy = legacy_aliases(registry)

    if any(alias in legacy for alias in active):
        if len(active) != 1:
            fail("legacy model aliases must run alone")
        target_unit = legacy[active[0]]
        stops = [u for u in dict.fromkeys(all_managed + all_legacy_stop) if u != target_unit]
        for unit in stops:
            print(f"STOP\t{unit}")
        print(f"START\t{target_unit}")
        # Signal the legacy fire-and-forget path so callers can warn that there
        # is no /ready gate and providers.ivy is not rewritten for legacy units.
        print(f"LEGACY\t{target_unit}")
        return 0

    resolved = validate_active(registry, active)
    target_units = [str(model["unit"]) for _, model in resolved]
    stops = [
        u for u in dict.fromkeys(all_managed + all_legacy_stop)
        if u not in target_units
    ]
    for unit in stops:
        print(f"STOP\t{unit}")
    for unit in target_units:
        print(f"START\t{unit}")
    for key, model in resolved:
        print(f"ENDPOINT\t{key}\t{int(model['port'])}")
        print(f"PI_ACTIVE\t{key}")
    return 0


def cmd_stop_list(args: argparse.Namespace) -> int:
    registry = load_registry(args.registry)
    for unit in dict.fromkeys(managed_units(registry) + legacy_stop_units(registry)):
        print(unit)
    return 0


def cmd_unit(args: argparse.Namespace) -> int:
    registry = load_registry(args.registry)
    legacy = legacy_aliases(registry)
    alias = args.alias.removesuffix(".service")
    if alias in legacy:
        print(legacy[alias])
        return 0
    _, model = resolve_model_alias(registry, args.alias)
    print(model["unit"])
    return 0


def cmd_runtime_image(args: argparse.Namespace) -> int:
    registry = load_registry(args.registry)
    runtime = registry.get("runtime", {})
    image = runtime.get("image")
    if not image:
        fail("registry runtime.image is missing")
    print(image)
    return 0


def cmd_active_aliases(args: argparse.Namespace) -> int:
    registry = load_registry(args.registry)
    active_units = set(args.units)
    for key, model in registry["models"].items():
        if model.get("unit") in active_units:
            # One alias per line: newline-delimited output is unambiguous for
            # callers reading into a bash array (mapfile), unlike space-joined.
            print(key)
    return 0


def cmd_render_pi(args: argparse.Namespace) -> int:
    registry = load_registry(args.registry)
    provider_id = str(registry.get("provider", {}).get("id", "ivy"))
    existing = load_json(args.out, missing_ok=True)
    providers = existing.get("providers")
    if providers is None:
        providers = {}
    if not isinstance(providers, dict):
        fail(f"{args.out}: providers must be an object")

    if args.active:
        providers[provider_id] = render_provider(registry, list(args.active), args.host)
    else:
        providers.pop(provider_id, None)

    if args.drop_legacy:
        # Keep ivy-ds4: DS4 remains available for models not in Gufo until the
        # later DS4 cleanup pass.
        providers.pop("ivy-gufo", None)

    output = dict(existing)
    output.setdefault("$schema", "https://pi.dev/schemas/models.schema.json")
    output["providers"] = providers
    if args.dry_run:
        print(json.dumps(output, indent=2))
    else:
        write_atomic(args.out, output)
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--registry", type=Path, required=True)
    sub = parser.add_subparsers(dest="command", required=True)

    p = sub.add_parser("plan", help="validate active aliases and print STOP/START/ENDPOINT/PI_ACTIVE lines")
    p.add_argument("--active", nargs="*", default=[])
    p.set_defaults(func=cmd_plan)

    p = sub.add_parser("stop-list", help="print all managed and legacy stop units")
    p.set_defaults(func=cmd_stop_list)

    p = sub.add_parser("unit", help="resolve one alias to its systemd unit")
    p.add_argument("--alias", required=True)
    p.set_defaults(func=cmd_unit)

    p = sub.add_parser("runtime-image", help="print the registry's pinned Gufo image")
    p.set_defaults(func=cmd_runtime_image)

    p = sub.add_parser("active-aliases", help="map active systemd unit names back to registry aliases")
    p.add_argument("--units", nargs="*", default=[])
    p.set_defaults(func=cmd_active_aliases)

    p = sub.add_parser("render-pi", help="atomically write the managed providers.ivy fragment")
    p.add_argument("--out", type=Path, required=True)
    p.add_argument("--host", required=True, help="ivy LAN address to put in baseUrl")
    p.add_argument("--active", nargs="*", default=[])
    p.add_argument("--drop-legacy", action="store_true",
                   help="also remove the superseded ivy-gufo provider (keep ivy-ds4)")
    p.add_argument("--dry-run", action="store_true")
    p.set_defaults(func=cmd_render_pi)
    return parser


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    return int(args.func(args))


if __name__ == "__main__":
    raise SystemExit(main())
