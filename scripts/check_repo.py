#!/usr/bin/env python3
"""Static repo consistency checks for `just check`.

No secrets and no network are required. Validates:

  1. hosts/ivy/model-registry.json <-> quadlet agreement: the quadlet file
     exists, its stem matches the registry `unit`, `ContainerName=` matches
     `container`, `PublishPort=` and Exec `--port` expose the registry `port`,
     and `pi.contextWindow` equals the quadlet `--context`. A positive quadlet
     `--max-tokens` must equal `pi.maxTokens`; `--max-tokens -1`/unlimited is
     allowed because `pi.maxTokens` is a client-side cap.
  2. inventory/inventory.toml.example is well-formed TOML with the expected
     shape; and when secrets/inventory.toml exists it carries no `replace-me`
     placeholders and its SSH public keys are well-formed (the I-5
     placeholder-key footgun).
  3. rendered quadlets under artifacts/render/ contain no unresolved Jinja
     markers (skipped when artifacts/ is absent).
  4. just recipes never pass the HF token inline in a container flag
     (`--env HF_TOKEN=...` / `-e HF_TOKEN=...`), which would put it in
     process argv (visible via `ps` and /proc/<pid>/cmdline). The safe form
     is exporting the value into the podman process environment and passing
     `--env HF_TOKEN` with no inline value (S-3 regression guard).

Exit code 0 = clean, 1 = one or more failures.
"""

from __future__ import annotations

import base64
import binascii
import json
import re
import sys
import tomllib
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
ERRORS: list[str] = []


def error(msg: str) -> None:
    ERRORS.append(msg)


def ok(msg: str) -> None:
    print(f"  ok: {msg}")


# ---------- 1. registry <-> quadlets ----------

def check_registry_quadlets() -> None:
    reg_path = REPO_ROOT / "hosts" / "ivy" / "model-registry.json"
    qdir = REPO_ROOT / "hosts" / "ivy" / "quadlets" / "containers"
    try:
        registry = json.loads(reg_path.read_text())
    except (OSError, json.JSONDecodeError) as exc:
        error(f"cannot read {reg_path.relative_to(REPO_ROOT)}: {exc}")
        return
    models = registry.get("models", {})
    if not models:
        error("registry has no models")
        return

    for key, model in models.items():
        quadlet_name = model.get("quadlet")
        unit = model.get("unit", "")
        if not quadlet_name:
            error(f"{key}: registry entry has no 'quadlet'")
            continue
        qpath = qdir / quadlet_name
        if not qpath.exists():
            error(f"{key}: quadlet file missing: hosts/ivy/quadlets/containers/{quadlet_name}")
            continue
        text = qpath.read_text()

        # quadlet stem (foo.container.j2 -> foo) + .service must equal registry unit
        stem = quadlet_name
        for suffix in (".container.j2", ".j2"):
            if stem.endswith(suffix):
                stem = stem[: -len(suffix)]
                break
        derived_unit = f"{stem}.service"
        if derived_unit != unit:
            error(f"{key}: registry unit '{unit}' != quadlet-derived '{derived_unit}'")

        cn = re.search(r"^ContainerName=(\S+)", text, re.M)
        if not cn:
            error(f"{key}: {quadlet_name}: no ContainerName=")
        elif model.get("container") and cn.group(1) != model["container"]:
            error(f"{key}: ContainerName '{cn.group(1)}' != registry container '{model['container']}'")

        port = model.get("port")
        pub_lines = [l.strip() for l in text.splitlines() if l.strip().startswith("PublishPort=")]
        if not pub_lines:
            error(f"{key}: {quadlet_name}: no PublishPort=")
        elif f":{port}:" not in " ".join(pub_lines):
            error(f"{key}: registry port {port} not exposed in {quadlet_name} PublishPort")
        exec_port = re.search(r"--port\s+(\d+)", text)
        if not exec_port:
            error(f"{key}: {quadlet_name}: no --port in Exec")
        elif port is not None and int(exec_port.group(1)) != int(port):
            error(f"{key}: registry port {port} != quadlet --port {exec_port.group(1)}")

        # Companion entries (asr/embedding/rerank) have no pi metadata and no
        # --context flag; unit/container/port checks above still apply.
        if model.get("companion"):
            continue

        pi = model.get("pi", {})
        ctx = re.search(r"--context\s+(\d+)", text)
        cw = pi.get("contextWindow")
        if not ctx:
            error(f"{key}: {quadlet_name}: no --context in Exec")
        elif cw is not None and int(ctx.group(1)) != int(cw):
            error(f"{key}: pi.contextWindow {cw} != quadlet --context {ctx.group(1)}")

        mt = pi.get("maxTokens")
        if not isinstance(mt, int) or mt <= 0:
            error(f"{key}: pi.maxTokens must be a positive int (got {mt!r})")
        else:
            exec_mt = re.search(r"--max-tokens\s+(-?\d+)", text)
            if exec_mt:
                server_mt = int(exec_mt.group(1))
                if server_mt > 0 and server_mt != mt:
                    error(f"{key}: pi.maxTokens {mt} != quadlet --max-tokens {server_mt}")

    ok(f"registry<->quadlets: {len(models)} model(s) checked")


# ---------- 2. inventory ----------

def valid_ssh_key(line: str) -> tuple[bool, str]:
    """Return (True, '') or (False, reason) for one ssh public key line."""
    line = line.strip()
    if not line:
        return False, "empty"
    parts = line.split()
    if len(parts) < 2:
        return False, "missing key material"
    ktype, b64 = parts[0], parts[1]
    if not (ktype.startswith("ssh-") or ktype.startswith("ecdsa-")):
        return False, f"unrecognized key type '{ktype}'"
    try:
        raw = base64.b64decode(b64, validate=True)
    except (binascii.Error, ValueError):
        return False, "key body is not valid base64"
    if len(raw) < 8:
        return False, "decoded key too short"
    type_len = int.from_bytes(raw[:4], "big")
    if type_len < 4 or 4 + type_len > len(raw):
        return False, "malformed length prefix"
    if raw[4:4 + type_len] != ktype.encode():
        return False, "decoded type does not match the key-type prefix"
    return True, ""


def check_inventory() -> None:
    example = REPO_ROOT / "inventory" / "inventory.toml.example"
    if not example.exists():
        error("inventory/inventory.toml.example is missing")
        return
    try:
        with example.open("rb") as fh:
            data = tomllib.load(fh)
    except tomllib.TOMLDecodeError as exc:
        error(f"inventory.toml.example is not valid TOML: {exc}")
        return

    keys = data.get("defaults", {}).get("ssh_keys")
    if not isinstance(keys, list) or not keys:
        error("inventory.toml.example: [defaults].ssh_keys must be a non-empty list")
    hosts = data.get("hosts", {})
    if not hosts:
        error("inventory.toml.example: no [hosts.*] sections")
    else:
        for name, cfg in hosts.items():
            if not isinstance(cfg, dict) or "ip" not in cfg:
                error(f"inventory.toml.example: hosts.{name} missing 'ip'")
    ok("inventory.toml.example: well-formed")

    real = REPO_ROOT / "secrets" / "inventory.toml"
    if not real.exists():
        ok("secrets/inventory.toml absent (skipping real-inventory validation)")
        return
    if "replace-me" in real.read_text():
        error("secrets/inventory.toml still contains 'replace-me' placeholder(s)")
    try:
        with real.open("rb") as fh:
            rdata = tomllib.load(fh)
    except tomllib.TOMLDecodeError as exc:
        error(f"secrets/inventory.toml is not valid TOML: {exc}")
        return
    rkeys = rdata.get("defaults", {}).get("ssh_keys", [])
    if not isinstance(rkeys, list) or not rkeys:
        error("secrets/inventory.toml: [defaults].ssh_keys must be a non-empty list")
        return
    problems = 0
    for i, k in enumerate(rkeys):
        good, reason = valid_ssh_key(k)
        if not good:
            error(f"secrets/inventory.toml: defaults.ssh_keys[{i}] invalid: {reason}")
            problems += 1
    if not problems:
        ok(f"secrets/inventory.toml: {len(rkeys)} ssh key(s) well-formed, no placeholders")


# ---------- 3. rendered quadlets ----------

def check_rendered(render_root: Path | None = None) -> None:
    if render_root is None:
        render_root = REPO_ROOT / "artifacts" / "render"
    if not render_root.exists():
        ok(f"{render_root} absent (skipping rendered-quadlet marker check)")
        return
    bad = []
    for path in sorted(render_root.rglob("*")):
        if not path.is_file():
            continue
        try:
            text = path.read_text(errors="replace")
        except OSError:
            continue
        if re.search(r"\{\{|\{%|\{#|\}\}|%\}|#\}", text):
            try:
                bad.append(str(path.relative_to(REPO_ROOT)))
            except ValueError:
                bad.append(str(path))
    if bad:
        for b in bad:
            error(f"unresolved Jinja marker in rendered file: {b}")
    else:
        ok("rendered quadlets: no unresolved Jinja markers")


# ---------- 4. secrets never in argv ----------

# Matches a container env flag carrying an inline value for a secret-looking
# variable. `--env HF_TOKEN` / `-e HF_TOKEN` (no `=`) is the safe form and is
# not matched. Extend the variable list if other secrets enter argv-land.
SECRET_ARGV_RE = re.compile(r"(?:--env[ =]|-e[ =]?)HF_TOKEN=\S")


def check_secret_argv() -> None:
    just_files = sorted((REPO_ROOT / "just").glob("*.just"))
    root_justfile = REPO_ROOT / "justfile"
    if root_justfile.exists():
        just_files.append(root_justfile)
    bad: list[str] = []
    for path in just_files:
        try:
            lines = path.read_text().splitlines()
        except OSError as exc:
            error(f"cannot read {path}: {exc}")
            continue
        for i, line in enumerate(lines, 1):
            if SECRET_ARGV_RE.search(line):
                try:
                    rel = path.relative_to(REPO_ROOT)
                except ValueError:
                    rel = path
                bad.append(f"{rel}:{i}: {line.strip()}")
    if bad:
        for b in bad:
            error("HF token passed inline in argv (export it and pass "
                  f"--env HF_TOKEN with no value): {b}")
    else:
        ok(f"just recipes: no inline HF_TOKEN= argv passing ({len(just_files)} file(s))")


def finish(ok_message: str) -> int:
    if ERRORS:
        print(f"\nFAIL: {len(ERRORS)} problem(s):", file=sys.stderr)
        for e in ERRORS:
            print(f"  - {e}", file=sys.stderr)
        return 1
    print(ok_message)
    return 0


def main(argv: list[str] | None = None) -> int:
    import argparse
    ap = argparse.ArgumentParser(prog="check_repo.py", description=__doc__)
    ap.add_argument("--rendered", type=Path, metavar="DIR",
                    help="check only this rendered-quadlet dir for unresolved "
                         "Jinja markers, then exit (used by `just sync`)")
    ap.add_argument("--inventory", action="store_true",
                    help="check only inventory example/real secrets for "
                         "placeholders and malformed SSH keys, then exit "
                         "(used by real Ignition builds)")
    args = ap.parse_args(argv)

    if args.rendered is not None:
        check_rendered(args.rendered)
        return finish(f"PASS: no unresolved Jinja markers in {args.rendered}")

    if args.inventory:
        check_inventory()
        return finish("PASS: inventory checks clean")

    print("check_repo: static consistency checks")
    check_registry_quadlets()
    check_inventory()
    check_rendered()
    check_secret_argv()
    return finish("\nPASS: all checks clean")


if __name__ == "__main__":
    raise SystemExit(main())
