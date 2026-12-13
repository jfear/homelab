# Power management for hosts that are not always on (dataripper).

# Wake a host with Wake-on-LAN. MAC stays in inventory/hosts.sh (gitignored).
wake host:
    #!/usr/bin/env bash
    set -euo pipefail
    source inventory/hosts.sh
    mac=$(host_mac "{{host}}")
    [ -n "$mac" ] || { echo "set HOST_{{host}}_WOL_MAC in inventory/hosts.sh"; exit 1; }
    wakeonlan "$mac"

# Graceful shutdown
off host:
    #!/usr/bin/env bash
    set -euo pipefail
    source inventory/hosts.sh
    ip=$(host_ip "{{host}}")
    ssh "core@${ip}" 'sudo systemctl poweroff'
