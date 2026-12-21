# Deploy quadlets to a host and manage AI model lifecycle.

# --delete makes the remote directory repo-managed: anything not rendered is
# removed. LAN binds come from the rendered units, so nothing is substituted on
# the host afterwards.
# Render <host>/quadlets/*.container.j2, push to ~/.config/containers/systemd, reload.
sync host:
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

    ssh "core@${ip}" "mkdir -p .config/containers/systemd"
    rsync -avz --delete --exclude=.gitkeep "$stage/" "core@${ip}:.config/containers/systemd/"
    ssh "core@${ip}" "systemctl --user daemon-reload"
    echo "quadlets synced to {{host}}"

# Load one or more models on ivy and unload the others (examples:
# `just serve ivy deepseek-v41`, `just serve ivy qwen38-flash qwen4`, or
# legacy `just serve ivy ds4`). Aliases and memory/solo rules live in
# hosts/<host>/model-registry.json.
# Serve one or more registry models (or legacy ds4) and update pi models.json.
serve host *models:
    #!/usr/bin/env bash
    set -euo pipefail
    [ -n '{{models}}' ] || { echo "usage: just serve {{host}} <alias> [alias...]"; exit 1; }
    ip=$(just ip "{{host}}")
    reg="hosts/{{host}}/model-registry.json"
    models=({{models}})
    plan=$(python3 scripts/ivy_models.py --registry "$reg" plan --active "${models[@]}")

    stop_units=(); start_units=(); endpoints=(); pi_active=()
    while IFS=$'\t' read -r kind a b; do
        [ -n "${kind:-}" ] || continue
        case "$kind" in
            STOP) stop_units+=("$a");;
            START) start_units+=("$a");;
            ENDPOINT) endpoints+=("$b");;
            PI_ACTIVE) pi_active+=("$a");;
        esac
    done <<< "$plan"

    if [ -n "${stop_units[*]:-}" ]; then
        ssh "core@${ip}" "systemctl --user stop ${stop_units[*]} 2>/dev/null || true"
    fi
    ssh "core@${ip}" "systemctl --user start ${start_units[*]}"
    if [ -n "${endpoints[*]:-}" ]; then
        ssh "core@${ip}" "bash -s -- ${endpoints[*]}" <<'REMOTE'
    set -euo pipefail
    for p in "$@"; do
        curl -fsS -m 5 "http://127.0.0.1:${p}/ready" >/dev/null
        curl -fsS -m 10 "http://127.0.0.1:${p}/v1/models" >/dev/null
        echo "ready: port $p"
    done
    REMOTE
    fi

    if [ -n "${pi_active[*]:-}" ]; then
        python3 scripts/ivy_models.py --registry "$reg" render-pi \
            --out "$HOME/.pi/agent/models.json" --host "$ip" \
            --active "${pi_active[@]}"
    else
        python3 scripts/ivy_models.py --registry "$reg" render-pi \
            --out "$HOME/.pi/agent/models.json" --host "$ip"
    fi
    echo "served on {{host}}: ${models[*]}"

# Unload whatever model is running and clear the managed pi provider.
unserve host:
    #!/usr/bin/env bash
    set -euo pipefail
    ip=$(just ip "{{host}}")
    reg="hosts/{{host}}/model-registry.json"
    mapfile -t stop_units < <(python3 scripts/ivy_models.py --registry "$reg" stop-list)
    if [ -n "${stop_units[*]:-}" ]; then
        ssh "core@${ip}" "systemctl --user stop ${stop_units[*]} 2>/dev/null || true"
    fi
    python3 scripts/ivy_models.py --registry "$reg" render-pi \
        --out "$HOME/.pi/agent/models.json" --host "$ip"

# Regenerate local ~/.pi/agent/models.json from active units on ivy.
models-json host:
    #!/usr/bin/env bash
    set -euo pipefail
    ip=$(just ip "{{host}}")
    reg="hosts/{{host}}/model-registry.json"
    units=$(ssh "core@${ip}" "systemctl --user list-units --state=active --plain --no-legend" | awk '$1 ~ /\.service$/ {print $1}')
    # shellcheck disable=SC2086
    aliases=$(python3 scripts/ivy_models.py --registry "$reg" active-aliases --units $units)
    if [ -n "$aliases" ]; then
        # shellcheck disable=SC2086
        python3 scripts/ivy_models.py --registry "$reg" render-pi \
            --out "$HOME/.pi/agent/models.json" --host "$ip" --active $aliases
    else
        python3 scripts/ivy_models.py --registry "$reg" render-pi \
            --out "$HOME/.pi/agent/models.json" --host "$ip"
    fi
    echo "updated pi models.json from active units on {{host}}"

# Follow model logs (accepts registry aliases or unit names, including ds4).
logs host model:
    #!/usr/bin/env bash
    set -euo pipefail
    ip=$(just ip "{{host}}")
    reg="hosts/{{host}}/model-registry.json"
    unit=$(python3 scripts/ivy_models.py --registry "$reg" unit --alias '{{model}}')
    ssh "core@${ip}" "journalctl --user -u '$unit' -f"
