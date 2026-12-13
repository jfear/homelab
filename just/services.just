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

    rsync -avz --delete --exclude=.gitkeep "$stage/" "core@${ip}:.config/containers/systemd/"
    ssh "core@${ip}" "systemctl --user daemon-reload"
    echo "quadlets synced to {{host}}"

# Load one model on ivy and unload the others (e.g. `just serve ivy ds4`)
serve host model:
    #!/usr/bin/env bash
    set -euo pipefail
    ip=$(just ip "{{host}}")
    ssh "core@${ip}" "bash -s -- '{{model}}'" <<'REMOTE'
    set -euo pipefail
    model="$1"
    # stop every model unit first: only one model is loaded at a time
    systemctl --user stop ds4.service ollama.service gufo.service loom.service 2>/dev/null || true
    systemctl --user start "${model}.service"
    sleep 3
    systemctl --user --no-pager --full status "${model}.service" | head -n 12
    REMOTE

# Unload whatever model is running
unserve host:
    #!/usr/bin/env bash
    set -euo pipefail
    ip=$(just ip "{{host}}")
    ssh "core@${ip}" 'systemctl --user stop ds4.service ollama.service gufo.service loom.service 2>/dev/null || true'

# Follow model logs
logs host model:
    #!/usr/bin/env bash
    set -euo pipefail
    ip=$(just ip "{{host}}")
    ssh "core@${ip}" "journalctl --user -u '{{model}}' -f"
