# Deploy quadlets to a host and manage AI model lifecycle.

# Push <host>/quadlets to ~/.config/containers/systemd and reload.
# --delete means this directory is repo-managed: anything not in git is removed.
sync host:
    #!/usr/bin/env bash
    set -euo pipefail
    source inventory/hosts.sh
    ip=$(host_ip "{{host}}")
    [ -n "$ip" ] || { echo "set HOST_{{host}}_IP in inventory/hosts.sh"; exit 1; }
    rsync -avz --delete --exclude=.gitkeep "hosts/{{host}}/quadlets/" "core@${ip}:.config/containers/systemd/"
    ssh "core@${ip}" "bash -s -- '${ip}'" <<'REMOTE'
    set -euo pipefail
    lan_ip="$1"
    dir="$HOME/.config/containers/systemd"
    grep -rl '__LAN_IP__' "$dir" | xargs -r sed -i "s|__LAN_IP__|${lan_ip}|g"
    systemctl --user daemon-reload
    REMOTE
    echo "quadlets synced to {{host}}"

# Load one model on ivy and unload the others (e.g. `just serve ivy ds4`)
serve host model:
    #!/usr/bin/env bash
    set -euo pipefail
    source inventory/hosts.sh
    ip=$(host_ip "{{host}}")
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
    source inventory/hosts.sh
    ip=$(host_ip "{{host}}")
    ssh "core@${ip}" 'systemctl --user stop ds4.service ollama.service gufo.service loom.service 2>/dev/null || true'

# Follow model logs
logs host model:
    #!/usr/bin/env bash
    set -euo pipefail
    source inventory/hosts.sh
    ip=$(host_ip "{{host}}")
    ssh "core@${ip}" "journalctl --user -u '{{model}}' -f"
