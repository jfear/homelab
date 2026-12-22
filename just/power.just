# Power management for hosts that are not always on (dataripper).

# Wake a host with Wake-on-LAN. MAC stays in secrets/inventory.toml (gitignored).
wake host:
    #!/usr/bin/env bash
    set -euo pipefail
    mac=$(just mac "{{host}}")
    [ -n "$mac" ] || { echo "set hosts.{{host}}.wol_mac in secrets/inventory.toml"; exit 1; }
    wakeonlan "$mac"

# Graceful shutdown; interactive confirmation unless YES=1 (for scripts).
off host:
    #!/usr/bin/env bash
    set -euo pipefail
    ip=$(just ip "{{host}}")

    # Confirm on /dev/tty so a stray `just off <host>` cannot power a machine
    # down. Scripts pass YES=1 to skip the prompt; without a tty the command
    # fails closed (no reply) rather than shutting the host down blind.
    if [ "${YES:-}" != "1" ]; then
        reply=""
        if [ -r /dev/tty ] && [ -w /dev/tty ]; then
            printf 'About to power off %s (%s).\nType "off" to confirm: ' "{{host}}" "$ip"
            read -r reply </dev/tty || reply=""
        fi
        if [ "$reply" != "off" ]; then
            echo "aborting: re-run interactively to confirm, or set YES=1 to skip" >&2
            exit 1
        fi
    fi

    ssh "core@${ip}" 'sudo systemctl poweroff'
