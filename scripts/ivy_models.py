#!/usr/bin/env python3
"""Model registry helpers for ivy's Gufo quadlets and pi models.json.

Reads hosts/ivy/model-registry.json, validates solo/pair memory policy, maps
aliases to systemd units, generates the managed `providers.ivy` fragment in the
local ~/.pi/agent/models.json without touching unrelated providers, and renders
the `just model-ps` report of what is currently loaded and what it costs.
"""

from __future__ import annotations

import argparse
import contextlib
import json
import os
import sys
import tempfile
import urllib.error
import urllib.request
from pathlib import Path
from typing import NoReturn

GIB = 1024 ** 3
MIB = 1024 ** 2


def fail(message: str, code: int = 2) -> NoReturn:
    print(f"error: {message}", file=sys.stderr)
    raise SystemExit(code)


def to_int(value: object, default: int = 0) -> int:
    """Lenient int for host facts: systemd prints '' / '[not set]' for unset."""
    try:
        return int(str(value).strip())
    except ValueError:
        return default


def as_float(value: object, key: str) -> float:
    """Coerce a registry value to float with a registry-aware error."""
    if not isinstance(value, (int, float, str)):
        fail(f"registry value '{key}' must be a number (got {value!r})")
    try:
        return float(value)
    except ValueError:
        fail(f"registry value '{key}' must be a number (got {value!r})")


def as_int(value: object, key: str) -> int:
    """Coerce a registry value to int with a registry-aware error."""
    if not isinstance(value, (int, float, str)):
        fail(f"registry value '{key}' must be an integer (got {value!r})")
    try:
        return int(value)
    except ValueError:
        fail(f"registry value '{key}' must be an integer (got {value!r})")


def load_json(path: Path, *, missing_ok: bool = False) -> dict:
    if not path.exists():
        if missing_ok:
            return {}
        fail(f"missing file: {path}")
    try:
        raw: object = json.loads(path.read_text())
    except (OSError, json.JSONDecodeError) as error:
        fail(f"cannot read {path}: {error}")
    data = raw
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


def is_companion(model: dict) -> bool:
    """Companion-class models (ASR/embedding/rerank) run beside text models.

    They occupy Gufo per-task slots instead of the text-model slot, never get
    a pi models.json entry (no `pi` metadata), and `just serve` of text models
    never stops them. `just unserve` and `just unserve-model` do.
    """
    return bool(model.get("companion"))


def resident_models(registry: dict, resident_units: list[str],
                    exclude: list[tuple[str, dict]]) -> list[tuple[str, dict]]:
    """Registry models whose units are active but not part of the target set."""
    resident = set(resident_units)
    target_units = {str(model.get("unit")) for _, model in exclude}
    return [(key, model) for key, model in registry["models"].items()
            if model.get("unit") and str(model["unit"]) in resident
            and str(model["unit"]) not in target_units]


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


def validate_active(registry: dict, active: list[str],
                    resident_units: list[str] | None = None
                    ) -> tuple[list[tuple[str, dict]], list[tuple[str, dict]]]:
    """Validate a serve request; return (targets, resident_kept).

    `targets` are the resolved requested aliases; `resident_kept` are registry
    models that stay loaded alongside them (resident companions always; a
    resident text model when the request contains no text model). Memory and
    pairing policy is checked against targets + resident_kept.
    """
    if not active:
        fail("no active model aliases given")
    if len(set(active)) != len(active):
        fail("model aliases must not repeat")

    legacy = legacy_aliases(registry)
    if any(alias in legacy for alias in active):
        if len(active) != 1:
            fail("legacy model aliases must run alone")
        fail(f"'{active[0]}' is a legacy unit; use the legacy single-model path")

    resolved = [resolve_model_alias(registry, alias) for alias in active]
    text_targets = [(key, model) for key, model in resolved if not is_companion(model)]

    budget = registry.get("budget", {})
    usable = as_float(budget.get("usable_gib", 188), "budget.usable_gib")
    reserve = as_float(budget.get("reserve_gib", 12), "budget.reserve_gib")
    max_models = as_int(budget.get("max_models", 2), "budget.max_models")

    # Residents that stay loaded: companion units are never stopped by serve;
    # a resident text model stays when no text model is requested (starting a
    # companion must not unload the running LLM). Non-target resident text is
    # otherwise stopped by the plan, so it does not count against the budget.
    resident_kept: list[tuple[str, dict]] = []
    for key, model in resident_models(registry, resident_units or [], resolved):
        if is_companion(model) or not text_targets:
            resident_kept.append((key, model))

    effective = resolved + resident_kept
    check_text_policy(effective, max_models, len(text_targets))
    check_companion_slots(effective)
    check_budget(effective, reserve, usable)
    return resolved, resident_kept


def check_text_policy(effective: list[tuple[str, dict]], max_models: int,
                      requested_text: int) -> None:
    """At most max_models text models together; exclusive models run alone."""
    text = [(key, model) for key, model in effective if not is_companion(model)]
    if len(text) > max_models:
        fail(f"at most {max_models} text models may run together; "
             f"requested {requested_text} with {len(text)} active")
    if len(text) > 1 and any(model.get("exclusive") for _, model in text):
        exclusive = ", ".join(key for key, model in text if model.get("exclusive"))
        fail(f"exclusive model(s) must run alone: {exclusive}")


def check_companion_slots(effective: list[tuple[str, dict]]) -> None:
    """Gufo gives companions one slot per task; two same-task models would contend."""
    seen_tasks: dict[str, str] = {}
    for key, model in effective:
        if not is_companion(model):
            continue
        task = str(model.get("task", key))
        if task in seen_tasks:
            fail(f"companion task '{task}' already occupied by {seen_tasks[task]}")
        seen_tasks[task] = key


def check_budget(effective: list[tuple[str, dict]], reserve: float, usable: float) -> None:
    total = sum(as_float(model.get("budget_gib", 0), f"{key}.budget_gib")
                + as_float(model.get("cache_ram_gib", 0), f"{key}.cache_ram_gib")
                for key, model in effective)
    if total + reserve > usable:
        detail = ", ".join(
            f"{key}={model.get('budget_gib', 0)}+{model.get('cache_ram_gib', 0)} GiB"
            for key, model in effective
        )
        fail(
            f"memory budget exceeded: {detail} = {total:g} GiB + "
            f"{reserve:g} GiB reserve > {usable:g} GiB usable"
        )


def model_entry(model: dict, host: str) -> dict:
    pi = model.get("pi", {})
    ref = str(model.get("served_model_name", "model"))
    port = as_int(model["port"], f"{ref}.port")
    entry = {
        "id": pi.get("id", model["served_model_name"]),
        "name": pi.get("name", model.get("label", model["served_model_name"])),
        "baseUrl": f"http://{host}:{port}/v1",
        "reasoning": bool(pi.get("reasoning", True)),
        "contextWindow": as_int(pi.get("contextWindow", 262144), f"{ref}.pi.contextWindow"),
        "maxTokens": as_int(pi.get("maxTokens", 32768), f"{ref}.pi.maxTokens"),
    }
    if pi.get("input"):
        entry["input"] = list(pi["input"])
    return entry


def render_provider(registry: dict, active: list[str], host: str) -> dict:
    provider_cfg = registry.get("provider", {})
    provider_id = str(provider_cfg.get("id", "ivy"))
    resolved, _resident = validate_active(registry, active) if active else ([], [])
    # pi models.json is the text-model channel; companions never enter it.
    entries = [model_entry(model, host)
               for _, model in resolved if not is_companion(model)]
    if not entries:
        fail("active aliases contain no text models; companions never enter models.json")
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
        with contextlib.suppress(OSError):
            os.unlink(tmp)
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
        # Same companion policy as the managed path: legacy serve never stops
        # companion units (DS4 memory alongside companions is unmanaged).
        companion_units = {str(model.get("unit"))
                           for model in registry["models"].values() if is_companion(model)}
        stops = [u for u in dict.fromkeys(all_managed + all_legacy_stop)
                 if u != target_unit and u not in companion_units]
        for unit in stops:
            print(f"STOP\t{unit}")
        print(f"START\t{target_unit}")
        # Signal the legacy fire-and-forget path so callers can warn that there
        # is no /ready gate and legacy units are never added to providers.ivy.
        print(f"LEGACY\t{target_unit}")
        return 0

    resolved, _resident = validate_active(registry, active, args.resident)
    target_units = [str(model["unit"]) for _, model in resolved]
    text_targets = [model for _, model in resolved if not is_companion(model)]
    # Companions are persistent side-services: serve/plan only ever stop text
    # (and legacy) units, and only when a text model is part of the request.
    # `just unserve` / `just unserve-model` are the way to stop companions.
    stops = []
    if text_targets:
        companion_units = {str(model.get("unit"))
                           for model in registry["models"].values() if is_companion(model)}
        stops = [
            u for u in dict.fromkeys(all_managed + all_legacy_stop)
            if u not in target_units and u not in companion_units
        ]
    for unit in stops:
        print(f"STOP\t{unit}")
    for unit in target_units:
        print(f"START\t{unit}")
    for key, model in resolved:
        print(f"ENDPOINT\t{key}\t{as_int(model['port'], f'{key}.port')}")
        if not is_companion(model):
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
        if is_companion(model):
            # Companions have no pi entry; models.json stays text-only.
            continue
        if model.get("unit") in active_units:
            # One alias per line: newline-delimited output is unambiguous for
            # callers reading into a bash array (mapfile), unlike space-joined.
            print(key)
    return 0


# --- running-model report (`just model-ps`) ------------------------------------
#
# The recipe collects raw facts over ssh (unit state, cgroup memory, the RSS
# number Gufo logs itself, podman health, /proc/meminfo) as tab-separated
# lines; this command joins them with the registry and prints the table. Keeping
# the join here means the budget/policy numbers shown are the same ones
# `plan` enforces, and the formatting stays unit-testable.

def parse_ps_facts(text: str) -> dict:
    """Parse the `key\tfield\t...` lines emitted by the model-ps recipe."""
    facts: dict = {"host": "", "now": 0, "mem": {}, "units": {},
                   "rss": {}, "health": {}}
    for line in text.splitlines():
        parts = line.split("\t")
        kind = parts[0].strip()
        if kind == "HOST" and len(parts) > 1:
            facts["host"] = parts[1].strip()
        elif kind == "NOW" and len(parts) > 1:
            facts["now"] = to_int(parts[1])
        elif kind == "MEM" and len(parts) > 2:
            facts["mem"][parts[1].strip()] = to_int(parts[2])
        elif kind == "UNIT" and len(parts) > 3:
            facts["units"][parts[1].strip()] = {
                "since_epoch": to_int(parts[2]),
                "cgroup_bytes": to_int(parts[3]),
                # 'active', or 'activating' while a model is still loading.
                "state": (parts[4].strip() if len(parts) > 4 else "active"),
            }
        elif kind == "RSS" and len(parts) > 2:
            facts["rss"][parts[1].strip()] = to_int(parts[2]) * MIB
    return facts


def human_gib(value: float) -> str:
    """Render bytes readably: GiB for weights, MiB so a small RSS is not 0.0."""
    gib = value / GIB
    if gib < 1:
        return f"{value / MIB:.0f} MiB"
    return f"{gib:.0f} GiB" if gib >= 10 else f"{gib:.1f} GiB"


def human_duration(seconds: int) -> str:
    """Coarse uptime: a model load takes minutes, so seconds rarely matter."""
    if seconds < 0:
        seconds = 0
    if seconds < 90:
        return f"{seconds}s"
    minutes = seconds // 60
    if minutes < 90:
        return f"{minutes}m"
    hours, rest = divmod(minutes, 60)
    if hours < 48:
        return f"{hours}h{rest:02d}m"
    days, hours = divmod(hours, 24)
    return f"{days}d{hours:02d}h"


def probe_endpoint(host: str, port: int, path: str, *,
                   timeout: float = 4.0) -> tuple[str, str]:
    """GET http://host:port/path, returning (state, body) without raising.

    Ports are published on the LAN address only (pasta binds host-ip:port), so
    the probe must target that address — 127.0.0.1 never listens on ivy. The
    target is a registry port on a host from the local inventory, never a
    caller-supplied URL, and only GET is issued.
    """
    try:
        with urllib.request.urlopen(f"http://{host}:{port}{path}",
                                    timeout=timeout) as response:
            return "ok", response.read(65536).decode("utf-8", "replace")
    except urllib.error.HTTPError as error:
        # A server that answers with 404 is up but has no such route (legacy
        # DS4 has no /ready); report it instead of calling the model down.
        return f"http {error.code}", ""
    except (urllib.error.URLError, TimeoutError, OSError):
        return "unreachable", ""


def served_model_id(host: str, port: int, *, timeout: float = 4.0) -> str:
    """Model id reported by /v1/models, or '' when the endpoint is unusable."""
    state, body = probe_endpoint(host, port, "/v1/models", timeout=timeout)
    if state != "ok":
        return ""
    try:
        data = json.loads(body).get("data") or []
    except (json.JSONDecodeError, AttributeError):
        return ""
    return str(data[0].get("id", "")) if data else ""


def ps_ready_state(state: str) -> str:
    """Map a probe state to the READY column value."""
    if state == "ok":
        return "ready"
    # A 404 means the server is up but has no /ready route (legacy DS4).
    return "no /ready" if state.startswith("http 404") else state


def ps_row(key: str, model: dict, info: dict, facts: dict, host: str,
           *, probe: bool) -> dict:
    """Build one report row for a loaded registry model."""
    unit = str(model["unit"])
    rss_gufo = facts["rss"].get(unit, 0)
    port = as_int(model["port"], f"{key}.port")
    loading = info.get("state", "active") != "active"
    # The quadlets set Notify=healthy, so an active unit already passed its
    # health check; `activating` means the weights are still coming in.
    ready = "loading" if loading else ""
    served = ""
    if probe:
        state, _ = probe_endpoint(host, port, "/ready")
        probed = ps_ready_state(state)
        if probed == "ready" or not loading:
            ready = probed
        served = served_model_id(host, port)
    return {
        "alias": key,
        "class": "companion" if is_companion(model) else "text",
        "unit": unit,
        "port": port,
        "up_seconds": max(0, facts["now"] - info["since_epoch"]) if facts["now"] else 0,
        "rss_bytes": rss_gufo or info["cgroup_bytes"],
        # Gufo logs its own rss_mib; fall back to the cgroup counter (marked ~).
        "rss_source": "gufo" if rss_gufo else "cgroup",
        "reserved_gib": (as_float(model.get("budget_gib", 0), f"{key}.budget_gib")
                         + as_float(model.get("cache_ram_gib", 0),
                                    f"{key}.cache_ram_gib")),
        "state": "loading" if loading else "active",
        "ready": ready,
        "model_id": served or str(model.get("served_model_name", "")),
        "reported_id": served,
    }


def ps_rows(registry: dict, facts: dict, host: str, *, probe: bool = True
            ) -> list[dict]:
    """One row per loaded registry model, then any unmanaged/legacy leftovers."""
    units = facts["units"]
    now = facts["now"]
    rows = [ps_row(key, model, units[str(model["unit"])], facts, host, probe=probe)
            for key, model in registry["models"].items()
            if model.get("unit") and str(model["unit"]) in units]

    managed = {str(model.get("unit")) for model in registry["models"].values()}
    for unit, info in units.items():
        if unit in managed:
            continue
        # Active but not a managed model: a legacy unit (ds4) or drift. Shown so
        # `just model-ps` never hides memory that `plan` would have accounted.
        legacy = legacy_unit_alias(registry, unit)
        rows.append({
            "alias": legacy or unit.removesuffix(".service"),
            "class": "legacy" if legacy else "unmanaged",
            "unit": unit,
            "port": 0,
            "up_seconds": max(0, now - info["since_epoch"]) if now else 0,
            "rss_bytes": facts["rss"].get(unit, 0) or info["cgroup_bytes"],
            "rss_source": "cgroup",
            "reserved_gib": 0.0,
            "state": info.get("state", "active"),
            "ready": "",
            "model_id": "legacy unit (no registry entry)" if legacy
                        else "(not in registry)",
            "reported_id": "",
        })
    return rows


def legacy_unit_alias(registry: dict, unit: str) -> str:
    """Inverse of legacy.aliases: unit name back to `ds4`."""
    for alias, legacy_unit in legacy_aliases(registry).items():
        if legacy_unit == unit:
            return alias
    return ""


def ps_warnings(registry: dict, rows: list[dict]) -> list[str]:
    """Policy violations visible in the loaded set.

    Mirrors what `plan` refuses before a serve, but as warnings: the report is
    read-only, so it must not abort when a host has drifted (for instance a
    legacy unit that is still loaded next to a Gufo model).
    """
    budget = registry.get("budget", {})
    usable = as_float(budget.get("usable_gib", 188), "budget.usable_gib")
    reserve = as_float(budget.get("reserve_gib", 12), "budget.reserve_gib")
    max_models = as_int(budget.get("max_models", 2), "budget.max_models")

    text = [row for row in rows if row["class"] == "text"]
    reserved = sum(row["reserved_gib"] for row in rows)
    warnings: list[str] = []

    if reserved + reserve > usable:
        warnings.append(f"reserved {reserved:g} GiB exceeds the "
                        f"{usable - reserve:g} GiB budget")
    if len(text) > max_models:
        warnings.append(f"{len(text)} text models loaded; cap is {max_models}")

    if len(text) > 1:
        exclusive = [row["alias"] for row in text if
                     registry["models"].get(row["alias"], {}).get("exclusive")]
        if exclusive:
            warnings.append("exclusive model(s) running alongside another: "
                            f"{', '.join(exclusive)}")

    # Companion tasks are a one-per-slot resource, counted the way
    # check_companion_slots() does before a serve.
    tasks: dict[str, int] = {}
    for row in rows:
        if row["class"] != "companion":
            continue
        task = str(registry["models"].get(row["alias"], {}).get("task", row["alias"]))
        tasks[task] = tasks.get(task, 0) + 1
    warnings += [f"companion task '{task}' occupied {count} times"
                 for task, count in sorted(tasks.items()) if count > 1]

    return warnings + ps_row_warnings(registry, rows)


def ps_row_warnings(registry: dict, rows: list[dict]) -> list[str]:
    """Per-row drift: wrong model id, unaccounted units, dead endpoints."""
    warnings: list[str] = []
    for row in rows:
        model = registry["models"].get(row["alias"])
        if model and row["reported_id"] and row["reported_id"] != \
                str(model.get("served_model_name", "")):
            warnings.append(f"{row['alias']} serves {row['reported_id']!r}, "
                            f"registry says {model.get('served_model_name')!r}")
        if row["class"] == "legacy":
            # Legacy units are stopped by serve/unserve but carry no budget,
            # so memory they hold is invisible to `plan`.
            warnings.append(f"{row['alias']} ({row['unit']}) is a legacy unit: "
                            f"loaded, but not counted in the budget")
        elif row["class"] == "unmanaged":
            warnings.append(f"{row['unit']} is loaded but not in the registry")
        elif row["state"] != "loading" and row["ready"] in ("unreachable",
                                                            "no /ready"):
            # A loaded unit whose endpoint does not answer is why pi calls fail.
            warnings.append(f"{row['alias']} port {row['port']} {row['ready']}")
    return warnings


def ps_summary(registry: dict, facts: dict, rows: list[dict]) -> tuple[list[str], list[str]]:
    """Return (summary lines, warnings) for the loaded set."""
    budget = registry.get("budget", {})
    usable = as_float(budget.get("usable_gib", 188), "budget.usable_gib")
    reserve = as_float(budget.get("reserve_gib", 12), "budget.reserve_gib")
    max_models = as_int(budget.get("max_models", 2), "budget.max_models")

    text = [row for row in rows if row["class"] == "text"]
    companions = [row for row in rows if row["class"] == "companion"]
    reserved = sum(row["reserved_gib"] for row in rows)

    mem = facts["mem"]
    total = mem.get("MemTotal", 0)
    available = mem.get("MemAvailable", 0)
    # `free`'s definition: everything not free and not (re)claimable cache.
    used = total - mem.get("MemFree", 0) - mem.get("Buffers", 0) \
        - mem.get("Cached", 0) - mem.get("SReclaimable", 0)

    loading = sum(1 for row in rows if row["state"] == "loading")
    lines = [
        f"loaded        {len(text)} text (cap {max_models}), "
        f"{len(companions)} companion"
        + (f" ({loading} still loading)" if loading else ""),
        f"reserved      {reserved:g} GiB + {reserve:g} GiB reserve "
        f"of {usable:g} GiB usable",
    ]
    if total:
        lines.append(f"host memory   {human_gib(used)} used, "
                     f"{human_gib(available)} available of {human_gib(total)}")
    return lines, ps_warnings(registry, rows)


PS_HEADERS = ("ALIAS", "CLASS", "PORT", "UP", "RSS", "RESERVED", "READY", "MODEL")

PS_NOTES = ("notes         RSS is the server's own resident set (~ marks the "
            "cgroup fallback);\n              quantised weights sit in pinned "
            "unified memory, so host used/available\n              is the real "
            "headroom signal on Strix Halo.")


def ps_table(rows: list[dict]) -> list[list[str]]:
    """Render rows into aligned cell lists under PS_HEADERS."""
    return [[row["alias"],
             row["class"],
             str(row["port"]) if row["port"] else "-",
             human_duration(row["up_seconds"]),
             # RSS '~' = cgroup counter (no rss_mib in that unit's log).
             human_gib(row["rss_bytes"]) + ("~" if row["rss_source"] == "cgroup" else ""),
             # Legacy/unmanaged units have no registry reservation to compare.
             "-" if row["class"] in ("legacy", "unmanaged")
             else f"{row['reserved_gib']:g} GiB",
             # READY '-' = no probe: --no-probe, or a unit with no known port.
             row["ready"] or "-",
             row["model_id"]] for row in rows]


def cmd_ps(args: argparse.Namespace) -> int:
    registry = load_registry(args.registry)
    raw = sys.stdin.read() if args.facts == "-" else Path(args.facts).read_text()
    facts = parse_ps_facts(raw)
    host = args.host or facts["host"]
    rows = ps_rows(registry, facts, host, probe=not args.no_probe)
    summary, warnings = ps_summary(registry, facts, rows)

    if args.json:
        print(json.dumps({
            "host": facts["host"], "address": host,
            "models": [{k: v for k, v in row.items()
                        if k not in ("reported_id", "unit")} for row in rows],
            "summary": summary,
            "warnings": warnings,
        }, indent=2))
        return 0

    name = facts["host"]
    where = name if not host or name == host else f"{name} ({host})"
    print(f"running models on {where or 'the host'}")
    if not rows:
        print(f"  none — start one with `just serve {name or '<host>'} <alias>`")
        return 0

    table = ps_table(rows)
    widths = [max(len(header), *(len(row[i]) for row in table))
              for i, header in enumerate(PS_HEADERS)]
    lines = ["  ".join(h.ljust(widths[i]) for i, h in enumerate(PS_HEADERS))]
    lines += ["  ".join(cell.ljust(widths[i]) for i, cell in enumerate(row))
              for row in table]
    for line in lines:
        print(f"  {line}")

    print()
    for line in summary:
        print(line)
    print(PS_NOTES)
    if warnings:
        print()
        for warning in warnings:
            print(f"warning: {warning}", file=sys.stderr)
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

    text_active = [alias for alias in args.active
                   if not is_companion(resolve_model_alias(registry, alias)[1])]
    if text_active:
        providers[provider_id] = render_provider(registry, text_active, args.host)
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
    p.add_argument("--resident", nargs="*", default=[],
                   help="systemd units currently active on the host; resident "
                        "companions stay loaded and count against the budget")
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

    p = sub.add_parser("ps", help="render the `just model-ps` report from host facts on stdin")
    p.add_argument("--facts", default="-",
                   help="tab-separated host facts (HOST/NOW/MEM/UNIT/RSS/HEALTH lines); "
                        "'-' reads stdin, which is how the recipe pipes them")
    p.add_argument("--host", default="", help="LAN address to probe (default: facts HOST field)")
    p.add_argument("--no-probe", action="store_true",
                   help="skip the /ready and /v1/models probes (offline, or when the "
                        "report is generated without LAN access)")
    p.add_argument("--json", action="store_true", help="machine-readable output")
    p.set_defaults(func=cmd_ps)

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
