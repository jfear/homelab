#!/usr/bin/env python3
"""Unit tests for scripts/ivy_models.py — stdlib unittest, no third-party deps.

Run with:  just test        (or: python3 -m unittest discover -s tests -v)

The bulk of the suite runs against a synthetic registry fixture so the
solo/pair/exclusive/budget rules are deterministic; a final smoke test exercises
the real hosts/ivy/model-registry.json to catch drift in the committed config.
"""

from __future__ import annotations

import contextlib
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO_ROOT / "scripts"))

import ivy_models  # noqa: E402


def _model(key, unit, port, *, exclusive=False, budget=40, cache=8,
           ctx=262144, maxtok=32768, companion=False, task=None):
    container = unit.removesuffix(".service")
    model = {
        "label": key,
        "official_model_id": f"{key}-q2",
        "unit": unit,
        "container": container,
        "quadlet": f"{container}.container.j2",
        "port": port,
        "served_model_name": key,
        "exclusive": exclusive,
        "budget_gib": budget,
        "cache_ram_gib": cache,
    }
    if companion:
        model["companion"] = True
        model["task"] = task or key
        return model
    model["pi"] = {
        "id": key, "name": key, "reasoning": True,
        "contextWindow": ctx, "maxTokens": maxtok, "input": ["text"],
    }
    return model


def make_registry():
    """Synthetic registry: one exclusive big model + three pairable small ones."""
    return {
        "schema": 1,
        "provider": {
            "id": "ivy", "name": "ivy", "api": "openai-completions",
            "apiKey": "unused", "compat": {"thinkingFormat": "deepseek"},
        },
        "budget": {"usable_gib": 188, "reserve_gib": 12, "max_models": 2},
        "runtime": {
            "image": "ghcr.io/example/gufo-runtime@sha256:" + "a" * 64,
            "version": "0.44.0",
        },
        "legacy": {
            "stop_units": ["ds4.service", "gufo.service", "ollama.service"],
            "aliases": {"ds4": "ds4.service"},
        },
        "models": {
            "big": _model("big", "gufo-big.service", 18080,
                          exclusive=True, budget=156, cache=0),
            "small1": _model("small1", "gufo-small1.service", 18081),
            "small2": _model("small2", "gufo-small2.service", 18082),
            "small3": _model("small3", "gufo-small3.service", 18083),
            "asr1": _model("asr1", "gufo-asr1.service", 18090,
                           companion=True, task="asr", budget=6, cache=0),
            "asr2": _model("asr2", "gufo-asr2.service", 18091,
                           companion=True, task="asr", budget=6, cache=0),
            "emb1": _model("emb1", "gufo-emb1.service", 18092,
                           companion=True, task="embedding", budget=2, cache=0),
        },
    }


def run_cli(registry_path: Path, *argv):
    """Invoke the real CLI (parser + command func); return (stdout, rc, stderr)."""
    parser = ivy_models.build_parser()
    args = parser.parse_args(["--registry", str(registry_path), *argv])
    out, err = io.StringIO(), io.StringIO()
    try:
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = args.func(args)
        return out.getvalue(), rc, err.getvalue()
    except SystemExit as exc:  # fail() raises SystemExit with the exit code
        return out.getvalue(), exc.code, err.getvalue()


def _field(lines, kind, index):
    return [ln.split("\t")[index] for ln in lines if ln.startswith(kind + "\t")]


class SyntheticRegistryTest(unittest.TestCase):
    def setUp(self):
        self.td = tempfile.TemporaryDirectory()
        self.addCleanup(self.td.cleanup)
        self.reg = Path(self.td.name) / "registry.json"
        self.reg.write_text(json.dumps(make_registry()))

    def run_cli(self, *argv):
        return run_cli(self.reg, *argv)

    # ---- plan: managed models ----
    def test_plan_managed_solo(self):
        out, rc, _ = self.run_cli("plan", "--active", "small1")
        self.assertEqual(rc, 0)
        kinds = [ln.split("\t")[0] for ln in out.splitlines()]
        self.assertIn("START", kinds)
        self.assertIn("ENDPOINT", kinds)
        self.assertIn("PI_ACTIVE", kinds)
        self.assertNotIn("LEGACY", kinds)
        self.assertEqual(_field(out.splitlines(), "START", 1), ["gufo-small1.service"])
        ep = [ln.split("\t") for ln in out.splitlines() if ln.startswith("ENDPOINT")][0]
        self.assertEqual(ep[1:], ["small1", "18081"])
        self.assertEqual(_field(out.splitlines(), "PI_ACTIVE", 1), ["small1"])

    def test_plan_managed_pair(self):
        out, rc, _ = self.run_cli("plan", "--active", "small1", "small2")
        self.assertEqual(rc, 0)
        lines = out.splitlines()
        self.assertEqual(sorted(_field(lines, "START", 1)),
                         ["gufo-small1.service", "gufo-small2.service"])
        self.assertEqual(len(_field(lines, "ENDPOINT", 1)), 2)
        self.assertEqual(len(_field(lines, "PI_ACTIVE", 1)), 2)

    def test_plan_exclusive_rejected(self):
        _, rc, err = self.run_cli("plan", "--active", "big", "small1")
        self.assertNotEqual(rc, 0)
        self.assertIn("exclusive", err.lower())

    def test_plan_max_models_rejected(self):
        _, rc, err = self.run_cli("plan", "--active", "small1", "small2", "small3")
        self.assertNotEqual(rc, 0)
        self.assertIn("2", err)  # message mentions the max_models cap

    def test_plan_budget_rejected(self):
        # two 156 GiB models blow the 188 GiB budget even though neither is
        # exclusive-and-paired; use a fresh registry with a cheaper cap.
        reg = make_registry()
        reg["budget"]["usable_gib"] = 100
        path = Path(self.td.name) / "tight.json"
        path.write_text(json.dumps(reg))
        _, rc, err = run_cli(path, "plan", "--active", "small1", "small2")
        # small1+small2 = 40+8+40+8 = 96 + 12 reserve = 108 > 100 usable
        self.assertNotEqual(rc, 0)
        self.assertIn("budget", err.lower())

    # ---- plan: companions ----
    def test_plan_companion_solo(self):
        # Starting a companion stops nothing (not even other text models are
        # implied) and produces no pi entry.
        out, rc, _ = self.run_cli("plan", "--active", "asr1")
        self.assertEqual(rc, 0)
        lines = out.splitlines()
        self.assertEqual(_field(lines, "START", 1), ["gufo-asr1.service"])
        self.assertEqual(_field(lines, "STOP", 1), [])
        self.assertEqual(_field(lines, "ENDPOINT", 1), ["asr1"])
        self.assertEqual(_field(lines, "PI_ACTIVE", 1), [])

    def test_plan_text_serve_never_stops_companions(self):
        out, rc, _ = self.run_cli("plan", "--active", "small1")
        self.assertEqual(rc, 0)
        stops = _field(out.splitlines(), "STOP", 1)
        self.assertIn("gufo-small2.service", stops)
        self.assertIn("ds4.service", stops)
        for companion in ("gufo-asr1.service", "gufo-asr2.service", "gufo-emb1.service"):
            self.assertNotIn(companion, stops)

    def test_plan_text_plus_companion(self):
        out, rc, _ = self.run_cli("plan", "--active", "small1", "asr1")
        self.assertEqual(rc, 0)
        lines = out.splitlines()
        self.assertEqual(sorted(_field(lines, "START", 1)),
                         ["gufo-asr1.service", "gufo-small1.service"])
        self.assertEqual(_field(lines, "PI_ACTIVE", 1), ["small1"])
        self.assertEqual(len(_field(lines, "ENDPOINT", 1)), 2)

    def test_plan_companion_keeps_resident_text_model(self):
        # Serving only a companion must not unload the resident text model,
        # and two text models already at the cap stay valid.
        out, rc, _ = self.run_cli("plan", "--active", "asr1",
                                  "--resident", "gufo-small1.service", "gufo-small2.service")
        self.assertEqual(rc, 0)
        lines = out.splitlines()
        self.assertEqual(_field(lines, "STOP", 1), [])
        self.assertEqual(_field(lines, "START", 1), ["gufo-asr1.service"])

    def test_plan_companion_dup_task_rejected(self):
        _, rc, err = self.run_cli("plan", "--active", "asr1", "asr2")
        self.assertNotEqual(rc, 0)
        self.assertIn("companion task", err)

    def test_plan_companion_dup_task_with_resident_rejected(self):
        _, rc, err = self.run_cli("plan", "--active", "asr2",
                                  "--resident", "gufo-asr1.service")
        self.assertNotEqual(rc, 0)
        self.assertIn("companion task", err)

    def test_plan_companion_counts_against_budget(self):
        reg = make_registry()
        reg["budget"]["usable_gib"] = 19  # asr1(6) + resident emb1(2) + 12 reserve > 19
        path = Path(self.td.name) / "tight-companion.json"
        path.write_text(json.dumps(reg))
        _, rc, err = run_cli(path, "plan", "--active", "asr1",
                             "--resident", "gufo-emb1.service")
        self.assertNotEqual(rc, 0)
        self.assertIn("budget", err.lower())

    def test_plan_text_plus_companion_budget_rejected(self):
        reg = make_registry()
        reg["budget"]["usable_gib"] = 60  # small1(48) + asr1(6) + 12 reserve > 60
        path = Path(self.td.name) / "tight-pair.json"
        path.write_text(json.dumps(reg))
        _, rc, err = run_cli(path, "plan", "--active", "small1", "asr1")
        self.assertNotEqual(rc, 0)
        self.assertIn("budget", err.lower())

    def test_plan_companions_ignore_max_models_cap(self):
        # two text models + two companions: cap counts text only
        _, rc, err = self.run_cli("plan", "--active", "small1", "small2", "asr1", "emb1")
        self.assertEqual(rc, 0, err)

    def test_render_pi_rejects_companion_only_active(self):
        out_path = Path(self.td.name) / "models.json"
        out_path.write_text(json.dumps({"providers": {"ivy": {"models": []}}}))
        _, rc, _ = self.run_cli("render-pi", "--out", str(out_path),
                                "--host", "10.0.0.1", "--active", "asr1")
        self.assertEqual(rc, 0)
        prov = json.loads(out_path.read_text())["providers"]
        self.assertNotIn("ivy", prov)

    # ---- plan: legacy ----
    def test_plan_legacy_ds4(self):
        out, rc, _ = self.run_cli("plan", "--active", "ds4")
        self.assertEqual(rc, 0)
        lines = out.splitlines()
        kinds = [ln.split("\t")[0] for ln in lines]
        self.assertIn("LEGACY", kinds)
        self.assertNotIn("ENDPOINT", kinds)
        self.assertNotIn("PI_ACTIVE", kinds)
        self.assertEqual(_field(lines, "START", 1), ["ds4.service"])
        stops = _field(lines, "STOP", 1)
        self.assertNotIn("ds4.service", stops)      # target not stopped by itself
        self.assertIn("gufo-big.service", stops)    # managed units are stopped
        self.assertIn("ollama.service", stops)      # legacy stop units included

    def test_plan_legacy_together_rejected(self):
        _, rc, err = self.run_cli("plan", "--active", "ds4", "small1")
        self.assertNotEqual(rc, 0)
        self.assertIn("legacy", err)

    def test_plan_unknown_and_repeat_rejected(self):
        self.assertNotEqual(self.run_cli("plan", "--active", "nope")[1], 0)
        self.assertNotEqual(self.run_cli("plan", "--active", "small1", "small1")[1], 0)

    # ---- stop-list / unit / runtime-image / active-aliases ----
    def test_stop_list(self):
        out, rc, _ = self.run_cli("stop-list")
        self.assertEqual(rc, 0)
        units = out.splitlines()
        self.assertEqual(len(units), len(set(units)), "stop-list must be deduped")
        for expected in ("gufo-big.service", "gufo-small1.service",
                         "ds4.service", "ollama.service", "gufo.service"):
            self.assertIn(expected, units)

    def test_unit_resolution(self):
        cases = [("ds4", "ds4.service"),
                 ("small1", "gufo-small1.service"),
                 ("gufo-small1", "gufo-small1.service"),
                 ("gufo-small1.service", "gufo-small1.service")]
        for alias, expected in cases:
            with self.subTest(alias=alias):
                out, rc, _ = self.run_cli("unit", "--alias", alias)
                self.assertEqual(rc, 0)
                self.assertEqual(out.strip(), expected)

    def test_runtime_image(self):
        out, rc, _ = self.run_cli("runtime-image")
        self.assertEqual(rc, 0)
        self.assertTrue(out.strip().startswith("ghcr.io/example/gufo-runtime@sha256:"))

    def test_active_aliases_newline_delimited(self):
        out, rc, _ = self.run_cli("active-aliases", "--units",
                                  "gufo-small1.service", "gufo-big.service",
                                  "gufo-asr1.service", "ds4.service")
        self.assertEqual(rc, 0)
        # one alias per line; legacy ds4 has no registry model so is not
        # mapped, and companions never enter pi models.json
        self.assertEqual(sorted(out.splitlines()), ["big", "small1"])

    def test_active_aliases_empty_when_no_match(self):
        out, rc, _ = self.run_cli("active-aliases", "--units", "nonexistent.service")
        self.assertEqual(rc, 0)
        self.assertEqual(out.strip(), "")

    # ---- render-pi ----
    def _seed_models(self, extra_providers):
        path = Path(self.td.name) / "models.json"
        path.write_text(json.dumps({"providers": extra_providers}))
        return path

    def test_render_pi_writes_ivy_and_preserves_others(self):
        other = {"name": "other", "baseUrl": "http://x/v1",
                 "api": "openai-completions", "apiKey": "k", "models": []}
        ds4 = {"name": "ivy-ds4", "baseUrl": "http://y/v1",
               "api": "openai-completions", "apiKey": "unused", "models": []}
        out_path = self._seed_models({"other": other, "ivy-ds4": ds4})
        _, rc, _ = self.run_cli("render-pi", "--out", str(out_path),
                                "--host", "10.0.0.1", "--active", "small1")
        self.assertEqual(rc, 0)
        prov = json.loads(out_path.read_text())["providers"]
        self.assertEqual(set(prov), {"other", "ivy-ds4", "ivy"})
        self.assertEqual(prov["ivy"]["models"][0]["baseUrl"], "http://10.0.0.1:18081/v1")
        self.assertEqual(prov["ivy"]["models"][0]["contextWindow"], 262144)
        self.assertEqual(prov["ivy"]["compat"], {"thinkingFormat": "deepseek"})

    def test_render_pi_without_active_clears_only_ivy(self):
        other = {"name": "other", "baseUrl": "http://x/v1",
                 "api": "openai-completions", "apiKey": "k", "models": []}
        out_path = self._seed_models({"ivy": {"models": []}, "other": other})
        _, rc, _ = self.run_cli("render-pi", "--out", str(out_path), "--host", "10.0.0.1")
        self.assertEqual(rc, 0)
        prov = json.loads(out_path.read_text())["providers"]
        self.assertNotIn("ivy", prov)
        self.assertIn("other", prov)

    def test_render_pi_creates_missing_file_and_parent(self):
        out_path = Path(self.td.name) / "nested" / "dir" / "models.json"
        _, rc, _ = self.run_cli("render-pi", "--out", str(out_path),
                                "--host", "10.0.0.1", "--active", "small1")
        self.assertEqual(rc, 0)
        self.assertTrue(out_path.exists())
        # atomic write must not leave temp siblings behind
        leftovers = [p for p in out_path.parent.iterdir()
                     if p.name != "models.json" and p.name.startswith(".models.json.")]
        self.assertEqual(leftovers, [])

    def test_render_pi_dry_run_does_not_write(self):
        out_path = Path(self.td.name) / "models.json"
        stdout, rc, _ = self.run_cli("render-pi", "--out", str(out_path),
                                     "--host", "10.0.0.1", "--active", "small1",
                                     "--dry-run")
        self.assertEqual(rc, 0)
        self.assertFalse(out_path.exists())
        self.assertIn("ivy", json.loads(stdout)["providers"])

    def test_render_pi_drop_legacy_keeps_ds4(self):
        out_path = self._seed_models({
            "ivy-gufo": {"models": []},
            "ivy-ds4": {"models": []},
        })
        _, rc, _ = self.run_cli("render-pi", "--out", str(out_path),
                                "--host", "10.0.0.1", "--drop-legacy")
        self.assertEqual(rc, 0)
        prov = json.loads(out_path.read_text())["providers"]
        self.assertNotIn("ivy-gufo", prov)
        self.assertIn("ivy-ds4", prov)


def facts(units, *, now=1_800_000_000, mem=None, rss=None, states=None,
          host="ivy"):
    """Build the tab-separated fact stream the `just model-ps` recipe pipes in.

    `units` maps a systemd unit name to its cgroup byte count; `states` may mark
    a unit `activating` (still loading) and `rss` gives Gufo's own rss_mib.
    """
    lines = [f"HOST\t{host}", f"NOW\t{now}"]
    for key, value in (mem or {"MemTotal": 201_873_354_752,
                               "MemFree": 30_000_000_000,
                               "Cached": 30_000_000_000,
                               "Buffers": 0,
                               "SReclaimable": 500_000_000,
                               "MemAvailable": 60_000_000_000}).items():
        lines.append(f"MEM\t{key}\t{value}")
    for unit, cgroup in units.items():
        state = (states or {}).get(unit, "active")
        lines.append(f"UNIT\t{unit}\t{now - 600}\t{cgroup}\t{state}")
        if rss and unit in rss:
            lines.append(f"RSS\t{unit}\t{rss[unit]}")
    return "\n".join(lines) + "\n"


class PsReportTest(unittest.TestCase):
    """`just model-ps` joins host facts with the registry; no network probing."""

    def setUp(self):
        self.td = tempfile.TemporaryDirectory()
        self.addCleanup(self.td.cleanup)
        self.reg = Path(self.td.name) / "registry.json"
        self.reg.write_text(json.dumps(make_registry()))
        self.facts_file = Path(self.td.name) / "facts.tsv"

    def run_ps(self, body, *argv):
        self.facts_file.write_text(body)
        return run_cli(self.reg, "ps", "--facts", str(self.facts_file),
                       "--host", "10.0.0.1", "--no-probe", *argv)

    def rows(self, body):
        out, rc, _ = self.run_ps(body, "--json")
        self.assertEqual(rc, 0)
        return json.loads(out)

    # ---- facts parsing ----
    def test_parse_ps_facts_shapes(self):
        parsed = ivy_models.parse_ps_facts(
            facts({"gufo-small1.service": 1234}, rss={"gufo-small1.service": 900}))
        self.assertEqual(parsed["host"], "ivy")
        self.assertEqual(parsed["now"], 1_800_000_000)
        self.assertEqual(parsed["mem"]["MemTotal"], 201_873_354_752)
        self.assertEqual(parsed["units"]["gufo-small1.service"]["cgroup_bytes"], 1234)
        self.assertEqual(parsed["units"]["gufo-small1.service"]["state"], "active")
        # rss_mib arrives in MiB and is stored as bytes.
        self.assertEqual(parsed["rss"]["gufo-small1.service"], 900 * 1024 * 1024)

    def test_parse_ps_facts_tolerates_garbage(self):
        # systemd prints '' / '[not set]' for unset properties; short lines and
        # unknown kinds must not crash the report.
        parsed = ivy_models.parse_ps_facts(
            "UNIT\nJUNK\tstuff\nUNIT\tx.service\tabc\t[not set]\n")
        self.assertEqual(parsed["units"]["x.service"]["since_epoch"], 0)
        self.assertEqual(parsed["units"]["x.service"]["cgroup_bytes"], 0)
        self.assertEqual(parsed["units"]["x.service"]["state"], "active")

    # ---- rows ----
    def test_ps_lists_only_loaded_units(self):
        report = self.rows(facts({"gufo-small1.service": 1 << 30,
                                  "gufo-asr1.service": 1 << 24}))
        self.assertEqual([m["alias"] for m in report["models"]], ["small1", "asr1"])
        self.assertEqual([m["class"] for m in report["models"]], ["text", "companion"])
        # reserved = budget_gib + cache_ram_gib, the same sum check_budget enforces
        self.assertEqual([m["reserved_gib"] for m in report["models"]], [48.0, 6.0])

    def test_ps_prefers_gufo_rss_over_cgroup(self):
        body = facts({"gufo-small1.service": 4 << 30},
                     rss={"gufo-small1.service": 900})
        model = self.rows(body)["models"][0]
        self.assertEqual(model["rss_source"], "gufo")
        self.assertEqual(model["rss_bytes"], 900 * 1024 * 1024)

    def test_ps_falls_back_to_cgroup_rss(self):
        model = self.rows(facts({"gufo-small1.service": 4 << 30}))["models"][0]
        self.assertEqual(model["rss_source"], "cgroup")
        self.assertEqual(model["rss_bytes"], 4 << 30)

    def test_ps_marks_activating_units_as_loading(self):
        body = facts({"gufo-small1.service": 1 << 30},
                     states={"gufo-small1.service": "activating"})
        report = self.rows(body)
        self.assertEqual(report["models"][0]["state"], "loading")
        self.assertTrue(any("still loading" in line for line in report["summary"]))

    def test_ps_legacy_unit_is_reported_not_dropped(self):
        body = facts({"gufo-small1.service": 1 << 30, "ds4.service": 1 << 27})
        report = self.rows(body)
        legacy = [m for m in report["models"] if m["class"] == "legacy"]
        self.assertEqual([m["alias"] for m in legacy], ["ds4"])
        self.assertTrue(any("legacy unit" in w for w in report["warnings"]),
                        report["warnings"])

    def test_ps_unmanaged_unit_warns(self):
        body = facts({"gufo-small1.service": 1 << 30, "weird.service": 1 << 20})
        report = self.rows(body)
        self.assertEqual(report["models"][-1]["class"], "unmanaged")
        self.assertIn("weird.service is loaded but not in the registry",
                      report["warnings"])

    # ---- summary and policy warnings ----
    def test_ps_summary_memory_math(self):
        body = facts({"gufo-small1.service": 1 << 30})
        summary = "\n".join(self.rows(body)["summary"])
        # used mirrors `free`: total - free - buffers - cached - reclaimable
        self.assertIn("loaded        1 text (cap 2), 0 companion", summary)
        self.assertIn("reserved      48 GiB + 12 GiB reserve of 188 GiB usable",
                      summary)
        self.assertIn("host memory", summary)

    def test_ps_warns_over_text_cap(self):
        body = facts({f"gufo-small{i}.service": 1 << 30 for i in (1, 2, 3)})
        warnings = self.rows(body)["warnings"]
        self.assertIn("3 text models loaded; cap is 2", warnings)

    def test_ps_warns_exclusive_alongside_another(self):
        body = facts({"gufo-big.service": 1 << 30, "gufo-small1.service": 1 << 30})
        warnings = self.rows(body)["warnings"]
        self.assertTrue(any("exclusive" in w for w in warnings), warnings)

    def test_ps_warns_over_budget(self):
        # 156 + 48 + 48 = 252 GiB reserved, far past 188 - 12 GiB usable.
        body = facts({"gufo-big.service": 1 << 30,
                      "gufo-small1.service": 1 << 30,
                      "gufo-small2.service": 1 << 30})
        warnings = self.rows(body)["warnings"]
        self.assertTrue(any("exceeds the" in w for w in warnings), warnings)

    def test_ps_warns_duplicate_companion_task(self):
        body = facts({"gufo-asr1.service": 1 << 20, "gufo-asr2.service": 1 << 20})
        warnings = self.rows(body)["warnings"]
        self.assertIn("companion task 'asr' occupied 2 times", warnings)

    # ---- text rendering ----
    def test_ps_text_table_and_empty_state(self):
        out, rc, _ = self.run_ps(facts({"gufo-small1.service": 1 << 30}))
        self.assertEqual(rc, 0)
        self.assertIn("running models on ivy (10.0.0.1)", out)
        header, *body = out.splitlines()[1:]
        self.assertIn("ALIAS", header)
        self.assertTrue(any("small1" in line for line in body))

        out, rc, _ = self.run_ps(facts({}))
        self.assertEqual(rc, 0)
        self.assertIn("none", out)
        self.assertIn("just serve ivy", out)

    def test_ps_ready_state_mapping(self):
        self.assertEqual(ivy_models.ps_ready_state("ok"), "ready")
        self.assertEqual(ivy_models.ps_ready_state("http 404"), "no /ready")
        self.assertEqual(ivy_models.ps_ready_state("unreachable"), "unreachable")

    def test_human_formatters(self):
        self.assertEqual(ivy_models.human_gib(512 * 1024 * 1024), "512 MiB")
        self.assertEqual(ivy_models.human_gib(int(4.5 * 1024 ** 3)), "4.5 GiB")
        self.assertEqual(ivy_models.human_gib(104 * 1024 ** 3), "104 GiB")
        self.assertEqual(ivy_models.human_duration(45), "45s")
        self.assertEqual(ivy_models.human_duration(45 * 60), "45m")
        self.assertEqual(ivy_models.human_duration(3 * 3600), "3h00m")
        self.assertEqual(ivy_models.human_duration(50 * 3600), "2d02h")


class RealRegistrySmokeTest(unittest.TestCase):
    """Catch drift in the committed hosts/ivy/model-registry.json."""

    def setUp(self):
        self.reg = REPO_ROOT / "hosts" / "ivy" / "model-registry.json"
        self.assertTrue(self.reg.exists(), f"missing {self.reg}")

    def test_every_managed_alias_plans(self):
        reg = json.loads(self.reg.read_text())
        for key in reg["models"]:
            with self.subTest(model=key):
                _, rc, err = run_cli(self.reg, "plan", "--active", key)
                self.assertEqual(rc, 0, f"{key}: {err}")

    def test_legacy_ds4_plans_with_marker(self):
        out, rc, _ = run_cli(self.reg, "plan", "--active", "ds4")
        self.assertEqual(rc, 0)
        self.assertIn("LEGACY", out)

    def test_companion_entries_have_no_pi_metadata(self):
        reg = json.loads(self.reg.read_text())
        companions = [k for k, m in reg["models"].items() if m.get("companion")]
        self.assertTrue(companions, "registry should define companions")
        for key in companions:
            with self.subTest(model=key):
                model = reg["models"][key]
                self.assertNotIn("pi", model)
                self.assertIn("task", model)

    def test_model_ps_on_real_registry(self):
        # The recipe's own path: facts in, text report out, without probing.
        out, rc, err = run_cli(self.reg, "ps",
                               "--facts", str(Path("/dev/null")),
                               "--host", "10.0.0.1", "--no-probe")
        self.assertEqual(rc, 0, err)
        self.assertIn("running models on", out)

    def test_registry_quadlets_exist_and_match(self):
        reg = json.loads(self.reg.read_text())
        for key, model in reg["models"].items():
            with self.subTest(model=key):
                quadlet = REPO_ROOT / "hosts" / "ivy" / "quadlets" / "containers" / model["quadlet"]
                self.assertTrue(quadlet.exists(), f"missing quadlet {quadlet}")


if __name__ == "__main__":
    unittest.main()
