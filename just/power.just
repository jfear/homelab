# Power management for hosts that are not always on (dataripper).

# Wake a host with Wake-on-LAN. MAC stays in secrets/inventory.toml (gitignored).
wake host:
    #!/usr/bin/env bash
    set -euo pipefail
    mac=$(just mac "{{host}}")
    [ -n "$mac" ] || { echo "set hosts.{{host}}.wol_mac in secrets/inventory.toml"; exit 1; }
    wakeonlan "$mac"

# Graceful shutdown
off host:
    #!/usr/bin/env bash
    set -euo pipefail
    ip=$(just ip "{{host}}")
    ssh "core@${ip}" 'sudo systemctl poweroff'
