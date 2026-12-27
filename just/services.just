# Deploy quadlets to a host and manage AI model lifecycle.
#
# Recipe placement: `sync`/`status` are host-level and live in the Services
# group; the model lifecycle recipes (serve, unserve, unserve-model) and the
# read-only views (model-ps, models-json, pi-push, logs) are AI Models.

# --delete makes the remote directory repo-managed: anything not rendered is
# removed. LAN binds come from the rendered units, so nothing is substituted on
# the host afterwards.
# Render quadlets to ~/.config/containers/systemd and reload (--dry-run previews).
[group('Services')]
sync host dry_run="0":
    #!/usr/bin/env bash
    set -euo pipefail
    ip=$(just ip "{{host}}")
    [ -n "$ip" ] || { echo "set hosts.{{host}}.ip in secrets/inventory.toml"; exit 1; }

    # Seed the mirror from the source so the empty networks/volumes/pods dirs
    # survive; rsync --delete must not remove them on the host.
    stage="artifacts/render/{{host}}/quadlets"
    rm -rf "$stage"
    mkdir -p "$stage"
    rsync -a --exclude='*.j2' --exclude=.gitkeep "hosts/{{host}}/quadlets/" "$stage/"
    while IFS= read -r -d '' tpl; do
        out="$stage/${tpl#hosts/{{host}}/quadlets/}"
        out="${out%.j2}"
        mkdir -p "$(dirname "$out")"
        minijinja-cli --config-file minijinja.toml --define host="{{host}}" \
            --output "$out" "$tpl" secrets/inventory.toml
    done < <(find "hosts/{{host}}/quadlets" -name '*.j2' -print0)

    # Post-render safety: refuse to push a quadlet that kept a Jinja marker
    # (minijinja --strict catches missing vars; this catches stray literals).
    python3 scripts/check_repo.py --rendered "$stage"

    if [ "{{dry_run}}" = "1" ] || [ "{{dry_run}}" = "--dry-run" ]; then
        echo "dry run — changes that would be pushed to {{host}}:"
        rsync -avz --delete --dry-run --exclude=.gitkeep "$stage/" "core@${ip}:.config/containers/systemd/"
        exit 0
    fi

    ssh "core@${ip}" "mkdir -p .config/containers/systemd"
    rsync -avz --delete --exclude=.gitkeep "$stage/" "core@${ip}:.config/containers/systemd/"
    ssh "core@${ip}" "systemctl --user daemon-reload"
    echo "quadlets synced to {{host}}"

# Load one or more models on ivy and unload the other TEXT models (examples:
# `just serve ivy deepseek-v41`, `just serve ivy qwen38-flash qwen4`, or
# legacy `just serve ivy ds4`). Companion-class models (asr, embedding,
# rerank) are persistent: serving text models never stops them, serving only
# companions never stops the running text model, and they never enter pi
# models.json. Stop a companion with `just unserve-model`. Aliases and
# memory/solo rules live in hosts/<host>/model-registry.json.
# Serve one or more registry models (or legacy ds4) and update pi models.json.
[group('AI Models')]
serve host *models:
    #!/usr/bin/env bash
    set -euo pipefail
    [ -n '{{models}}' ] || { echo "usage: just serve {{host}} <alias> [alias...]"; exit 1; }
    ip=$(just ip "{{host}}")
    reg="hosts/{{host}}/model-registry.json"
    models=({{models}})
    # Units currently active on ivy: plan needs them so resident companions
    # stay running and count against the memory budget.
    mapfile -t resident_units < <(ssh "core@${ip}" "systemctl --user list-units --state=active --plain --no-legend" | awk '$1 ~ /\.service$/ {print $1}') || resident_units=()
    plan=$(python3 scripts/ivy_models.py --registry "$reg" plan --active "${models[@]}" --resident ${resident_units[@]+"${resident_units[@]}"})

    stop_units=(); start_units=(); endpoints=(); pi_active=(); legacy_serving=0
    while IFS=$'\t' read -r kind a b; do
        [ -n "${kind:-}" ] || continue
        case "$kind" in
            STOP) stop_units+=("$a");;
            START) start_units+=("$a");;
            ENDPOINT) endpoints+=("$b");;
            PI_ACTIVE) pi_active+=("$a");;
            LEGACY) legacy_serving=1;;
        esac
    done <<< "$plan"

    if [ "$legacy_serving" = 1 ]; then
        echo "note: legacy DS4 is fire-and-forget — no /ready gate." >&2
        echo "      Any managed providers.ivy entry is cleared; ivy-ds4 stays as-is." >&2
    fi

    if [ -n "${stop_units[*]:-}" ]; then
        # Stop each unit separately: a single `systemctl stop` transaction aborts
        # entirely if any listed unit is not loaded (legacy units may be absent).
        # Then verify every stop target is inactive before starting new models.
        stop_args=$(printf '%q ' "${stop_units[@]}")
        ssh "core@${ip}" "bash -s -- $stop_args" <<'REMOTE'
    set -euo pipefail
    for unit in "$@"; do
        systemctl --user stop "$unit" >/dev/null 2>&1 || true
    done
    for unit in "$@"; do
        if systemctl --user is-active --quiet "$unit"; then
            echo "failed to stop $unit before starting target model" >&2
            exit 1
        fi
    done
    REMOTE
    fi
    start_args=$(printf '%q ' "${start_units[@]}")
    serve_failed=0
    ssh "core@${ip}" "systemctl --user start $start_args" || serve_failed=1
    # Skip the readiness probe when start already failed: there is nothing to
    # wait for, and probing would just burn READY_TIMEOUT before diagnostics.
    if [ "$serve_failed" = 0 ] && [ -n "${endpoints[*]:-}" ]; then
        # Probe the LAN address, not 127.0.0.1: the quadlets publish on the
        # host IP only (pasta binds host-ip:port), so loopback never listens.
        # Retry while the model loads; READY_TIMEOUT caps the wait per port.
        ep_args=$(printf '%q ' "${endpoints[@]}")
        ip_arg=$(printf '%q' "$ip")
        ssh "core@${ip}" "READY_TIMEOUT='${READY_TIMEOUT:-}' bash -s -- $ip_arg $ep_args" <<'REMOTE' || serve_failed=1
    set -euo pipefail
    host_ip="$1"; shift
    timeout_s="${READY_TIMEOUT:-900}"
    for p in "$@"; do
        deadline=$(( $(date +%s) + timeout_s ))
        until curl -fsS -m 5 "http://${host_ip}:${p}/ready" >/dev/null 2>&1; do
            if [ "$(date +%s)" -ge "$deadline" ]; then
                echo "port $p on $host_ip not ready after ${timeout_s}s" >&2
                exit 1
            fi
            sleep 3
        done
        curl -fsS -m 10 "http://${host_ip}:${p}/v1/models" >/dev/null
        echo "ready: $host_ip:$p"
    done
    REMOTE
    fi

    # Fail fast with actionable output: if `systemctl start` or the readiness
    # probe failed, dump per-unit state and recent journal before exiting so the
    # cause is visible instead of just a port/timeout message.
    if [ "$serve_failed" = 1 ]; then
        echo "serve failed; collecting per-unit diagnostics..." >&2
        diag_args=$(printf '%q ' "${start_units[@]}")
        ssh "core@${ip}" "bash -s -- $diag_args" <<'REMOTE'
    set -uo pipefail
    for unit in "$@"; do
        echo "===== $unit ====="
        systemctl --user is-failed "$unit" && echo "(unit is in failed state)" || true
        systemctl --user status "$unit" --no-pager --full 2>&1 | tail -n 15 || true
        echo "--- recent journal (last 50 lines) ---"
        journalctl --user -u "$unit" --no-pager -n 50 2>&1 | tail -n 50 || true
    done
    REMOTE
        exit 1
    fi

    pi_updated=0
    if [ -n "${pi_active[*]:-}" ]; then
        python3 scripts/ivy_models.py --registry "$reg" render-pi \
            --out "$HOME/.pi/agent/models.json" --host "$ip" \
            --active "${pi_active[@]}"
        pi_updated=1
    elif [ "$legacy_serving" = 1 ]; then
        python3 scripts/ivy_models.py --registry "$reg" render-pi \
            --out "$HOME/.pi/agent/models.json" --host "$ip"
        pi_updated=1
    else
        # Companion-only serve: a text model may still be running and the
        # managed providers.ivy entry stays exactly as it is.
        echo "companion-only serve; pi models.json unchanged"
    fi

    # Pi clients on other machines (dataripper) read a copy of the same
    # providers.ivy. Best effort: they are Wake-on-LAN boxes.
    if [ "$pi_updated" = 1 ]; then
        just pi-sync-peers "{{host}}"
    fi
    echo "served on {{host}}: ${models[*]}"

# Stop one model or companion without touching the others (companions are
# never stopped by `just serve`; this is the per-unit stop, e.g.
# `just unserve-model ivy asr`). Refreshes pi models.json afterwards.
[group('AI Models')]
unserve-model host model:
    #!/usr/bin/env bash
    set -euo pipefail
    ip=$(just ip "{{host}}")
    reg="hosts/{{host}}/model-registry.json"
    unit=$(python3 scripts/ivy_models.py --registry "$reg" unit --alias '{{model}}')
    ssh "core@${ip}" "systemctl --user stop '$unit'"
    just models-json "{{host}}"
    echo "stopped {{model}} ($unit) on {{host}}"

# Unload all models and companions and clear the managed pi provider.
[group('AI Models')]
unserve host:
    #!/usr/bin/env bash
    set -euo pipefail
    ip=$(just ip "{{host}}")
    reg="hosts/{{host}}/model-registry.json"
    mapfile -t stop_units < <(python3 scripts/ivy_models.py --registry "$reg" stop-list)
    if [ -n "${stop_units[*]:-}" ]; then
        stop_args=$(printf '%q ' "${stop_units[@]}")
        ssh "core@${ip}" "bash -s -- $stop_args" <<'REMOTE'
    set -euo pipefail
    for unit in "$@"; do
        systemctl --user stop "$unit" >/dev/null 2>&1 || true
    done
    for unit in "$@"; do
        if systemctl --user is-active --quiet "$unit"; then
            echo "failed to stop $unit" >&2
            exit 1
        fi
    done
    REMOTE
    fi
    python3 scripts/ivy_models.py --registry "$reg" render-pi \
        --out "$HOME/.pi/agent/models.json" --host "$ip"
    just pi-sync-peers "{{host}}"

# Regenerate local ~/.pi/agent/models.json from active units on ivy.
[group('AI Models')]
models-json host:
    #!/usr/bin/env bash
    set -euo pipefail
    ip=$(just ip "{{host}}")
    reg="hosts/{{host}}/model-registry.json"
    mapfile -t units < <(ssh "core@${ip}" "systemctl --user list-units --state=active --plain --no-legend" | awk '$1 ~ /\.service$/ {print $1}')
    mapfile -t aliases < <(python3 scripts/ivy_models.py --registry "$reg" active-aliases --units ${units[@]+"${units[@]}"})
    if [ "${#aliases[@]}" -gt 0 ]; then
        python3 scripts/ivy_models.py --registry "$reg" render-pi \
            --out "$HOME/.pi/agent/models.json" --host "$ip" --active "${aliases[@]}"
    else
        python3 scripts/ivy_models.py --registry "$reg" render-pi \
            --out "$HOME/.pi/agent/models.json" --host "$ip"
    fi
    echo "updated pi models.json from active units on {{host}}"
    just pi-sync-peers "{{host}}"

# Push the managed providers.ivy into another pi client's ~/.pi/agent/models.json
# (dataripper by default). Clients have no repo checkout and never read ivy's
# unit list, so the laptop renders for them. The client's existing file is
# fetched first and rendered over with the same merge logic as `just
# models-json`: providers the client owns survive, and a popped providers.ivy
# (nothing textual served) disappears there too.
# Push the rendered providers.ivy to a pi client's ~/.pi/agent/models.json.
[group('AI Models')]
pi-push client="dataripper" host="ivy":
    #!/usr/bin/env bash
    set -euo pipefail
    ip=$(just ip "{{host}}")
    cip=$(just ip "{{client}}")
    reg="hosts/{{host}}/model-registry.json"
    # Same active-unit discovery as `models-json` above.
    mapfile -t units < <(ssh "core@${ip}" "systemctl --user list-units --state=active --plain --no-legend" | awk '$1 ~ /\.service$/ {print $1}')
    mapfile -t aliases < <(python3 scripts/ivy_models.py --registry "$reg" active-aliases --units ${units[@]+"${units[@]}"})

    remote=$(mktemp) stage=$(mktemp)
    trap 'rm -f "$remote" "$stage"' EXIT
    ssh "core@${cip}" 'cat .pi/agent/models.json' >"$remote" 2>/dev/null \
        || printf '{}\n' >"$remote"
    cp "$remote" "$stage"
    if [ "${#aliases[@]}" -gt 0 ]; then
        python3 scripts/ivy_models.py --registry "$reg" render-pi \
            --out "$stage" --host "$ip" --active "${aliases[@]}"
    else
        python3 scripts/ivy_models.py --registry "$reg" render-pi \
            --out "$stage" --host "$ip"
    fi
    if cmp -s "$remote" "$stage"; then
        echo "{{client}} pi models.json already in sync"
        exit 0
    fi
    # Write via temp + rename: pi may open the file at any moment.
    ssh "core@${cip}" \
        "install -Dm 0644 /dev/stdin .pi/agent/models.json.tmp && mv -f .pi/agent/models.json.tmp .pi/agent/models.json" \
        <"$stage"
    echo "pushed pi models.json to {{client}}"

# Best-effort fan-out to every pi client (PI_CLIENTS, default: dataripper).
# Called by serve / unserve / models-json. An offline client is a notice, not a
# failure — dataripper sleeps between bursts.
[private]
pi-sync-peers host="ivy":
    #!/usr/bin/env bash
    set -euo pipefail
    for client in ${PI_CLIENTS:-dataripper}; do
        cip=$(just ip "$client")
        if ! ssh -o BatchMode=yes -o ConnectTimeout=3 "core@${cip}" true 2>/dev/null; then
            echo "pi clients: $client is not reachable; skipped (run 'just pi-push $client' when it is up)"
            continue
        fi
        just pi-push "$client" "{{host}}" || echo "warning: pi-push $client failed" >&2
    done

# What is loaded, and what it costs: one row per loaded model unit with uptime,
# resident set, registry reservation, a /ready probe, and the model id the
# server actually reports. A mismatch with the registry, a budget or policy
# violation, or a loaded unit that is not in the registry, is a warning on
# stderr. Units still starting show READY=loading (the quadlets use
# Notify=healthy, so `active` already means the health check passed).
#
# RSS is the inference server's own resident set (Gufo logs rss_mib; `~` marks
# the cgroup fallback for units that log none). Quantised weights live in
# pinned unified memory on Strix Halo, so per-model RSS stays far below the
# reservation — the host used/available line is the real headroom signal.
# Show loaded models with memory use (JSON=1 machine output; NO_PROBE=1 skips probes).
[group('AI Models')]
model-ps host="ivy":
    #!/usr/bin/env bash
    set -euo pipefail
    ip=$(just ip "{{host}}")
    [ -n "$ip" ] || { echo "set hosts.{{host}}.ip in secrets/inventory.toml"; exit 1; }
    reg="hosts/{{host}}/model-registry.json"
    # Only units this repo can load (managed + legacy) are queried, so unrelated
    # user services never show up as models.
    mapfile -t units < <(python3 scripts/ivy_models.py --registry "$reg" stop-list)
    unit_args=$(printf '%q ' "${units[@]}")
    facts=$(ssh "core@${ip}" "bash -s -- $unit_args" <<'REMOTE'
    set -uo pipefail
    printf 'HOST\t%s\n' "$(hostnamectl --static 2>/dev/null || hostname)"
    printf 'NOW\t%s\n' "$(date +%s)"
    awk '/^(MemTotal|MemFree|Buffers|Cached|SReclaimable|MemAvailable):/ { gsub(":", "", $1); printf "MEM\t%s\t%d\n", $1, $2 * 1024 }' /proc/meminfo
    # One systemctl round-trip for every candidate unit. `activating` is included:
    # a model load takes minutes and is worth seeing rather than reporting as idle.
    loaded=$(systemctl --user show "$@" --no-pager -p Id -p ActiveState \
        -p ExecMainStartTimestamp -p MemoryCurrent 2>/dev/null | awk '
            BEGIN { RS = ""; FS = "\n" }
            {
                id = ""; state = ""; start = ""; mem = ""
                for (i = 1; i <= NF; i++) {
                    key = $i; sub(/=.*/, "", key); val = $i; sub(/^[^=]*=/, "", val)
                    if (key == "Id") id = val
                    else if (key == "ActiveState") state = val
                    else if (key == "ExecMainStartTimestamp") start = val
                    else if (key == "MemoryCurrent") mem = val
                }
                if ((state == "active" || state == "activating") && id != "")
                    print id "\t" start "\t" mem "\t" state
            }')
    while IFS=$'\t' read -r id start mem state; do
        [ -n "${id:-}" ] || continue
        epoch=$(date -d "$start" +%s 2>/dev/null || echo 0)
        printf 'UNIT\t%s\t%s\t%s\t%s\n' "$id" "$epoch" "${mem:-0}" "${state:-active}"
        # rss_mib=<MiB> on every served request is the only per-model number Gufo
        # exposes (no /metrics route); the newest logged line wins.
        rss=$(journalctl --user -u "$id" --no-pager -n 300 -o cat 2>/dev/null \
            | grep -oE 'rss_mib=[0-9]+' | tail -n 1 | cut -d= -f2)
        printf 'RSS\t%s\t%s\n' "$id" "${rss:-0}"
    done <<< "$loaded"
    REMOTE
    )
    args=(--host "$ip")
    [ "${NO_PROBE:-0}" = 1 ] && args+=(--no-probe)
    [ "${JSON:-0}" = 1 ] && args+=(--json)
    printf '%s\n' "$facts" | python3 scripts/ivy_models.py --registry "$reg" ps "${args[@]}"

# Follow model logs (accepts registry aliases or unit names, including ds4).
[group('AI Models')]
logs host model:
    #!/usr/bin/env bash
    set -euo pipefail
    ip=$(just ip "{{host}}")
    reg="hosts/{{host}}/model-registry.json"
    unit=$(python3 scripts/ivy_models.py --registry "$reg" unit --alias '{{model}}')
    ssh "core@${ip}" "journalctl --user -u '$unit' -f"

# Regenerate the local pi models.json from ivy's active model units.
# Thin alias for `just models-json ivy` (the common one-step refresh).
[group('AI Models')]
pi-reload:
    just models-json ivy

# Show host status: hostname, failed/active units, memory, disk, and GPU (ivy).
[group('Services')]
status host:
    #!/usr/bin/env bash
    set -euo pipefail
    ip=$(just ip "{{host}}")
    ssh "core@${ip}" 'bash -s' <<'REMOTE'
    set -uo pipefail
    echo "=== status: $(hostnamectl --static 2>/dev/null || hostname) ==="
    echo "--- uptime / load ---"; uptime
    echo "--- failed units (user) ---"
    systemctl --user --failed --plain --no-legend 2>/dev/null || echo "(none)"
    echo "--- failed units (system) ---"
    systemctl --failed --plain --no-legend 2>/dev/null || echo "(none)"
    echo "--- active user services ---"
    systemctl --user list-units --type=service --state=active --plain --no-legend 2>/dev/null | awk '{print "  " $1}'
    echo "--- memory ---"; free -h
    echo "--- disk ---"; df -h /; [ -d /var/mnt/models ] && df -h /var/mnt/models
    if command -v rocm-smi >/dev/null 2>&1; then
        echo "--- GPU (rocm-smi) ---"
        rocm-smi --showuse --showmemuse 2>/dev/null | sed -n '1,20p' || true
    fi
    REMOTE
