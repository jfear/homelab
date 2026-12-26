# Power management for hosts that are not always on (dataripper).

# Wake a host with Wake-on-LAN (--wait blocks until SSH; WAKE_TIMEOUT secs).
[group('Power')]
wake host wait="0":
    #!/usr/bin/env bash
    set -euo pipefail
    mac=$(just mac "{{host}}")
    [ -n "$mac" ] || { echo "set hosts.{{host}}.wol_mac in secrets/inventory.toml"; exit 1; }
    # Fedora's wol (wake-on-lan 0.7.x) defaults to UDP port 40000; port 9 keeps
    # parity with the previous PyPI wakeonlan behavior (standard WoL port).
    wol --port=9 "$mac"
    echo "sent Wake-on-LAN to {{host}} ($mac)"
    if [ "{{wait}}" = "1" ] || [ "{{wait}}" = "--wait" ]; then
        ip=$(just ip "{{host}}")
        [ -n "$ip" ] || { echo "set hosts.{{host}}.ip in secrets/inventory.toml"; exit 1; }
        timeout_s="${WAKE_TIMEOUT:-120}"
        echo "waiting up to ${timeout_s}s for {{host}} ($ip) to accept ssh..."
        deadline=$(( $(date +%s) + timeout_s ))
        while [ "$(date +%s)" -lt "$deadline" ]; do
            if ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new \
                "core@${ip}" true 2>/dev/null; then
                echo "{{host}} is up"
                exit 0
            fi
            sleep 3
        done
        echo "{{host}} did not come up within ${timeout_s}s" >&2
        exit 1
    fi

# Graceful shutdown; interactive confirmation unless YES=1 (for scripts).
[group('Power')]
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
