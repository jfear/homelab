# Butane -> Ignition for CoreOS hosts, plus first-install and kexec reprovision.
# Built .ign files are gitignored: they are artifacts, not source.

# Render <host>/<host>.bu.j2 (+ install.env.j2) and build <host>.ign from it.
# .bu, install.env and .ign are generated artifacts, gitignored.
# Templates whose template references ENV.* secrets (HF_TOKEN,
# DNS_ADMIN_PASSWORD) render through Proton Pass, using the matching dotenv
# reference files, so only the referenced values reach minijinja.
# Uses a local butane binary when present, else the butane container.
[private]
build host:
    #!/usr/bin/env bash
    set -euo pipefail
    bu="hosts/{{host}}/{{host}}.bu"
    ign="hosts/{{host}}/{{host}}.ign"
    tpl="$bu.j2"
    [ -f secrets/inventory.toml ] || {
        echo "missing secrets/inventory.toml"
        echo "  cp inventory/inventory.toml.example secrets/inventory.toml   # then fill it in"
        exit 1
    }
    # Reject placeholders and malformed SSH keys before they can render into
    # a real Ignition config.
    python3 scripts/check_repo.py --inventory

    # Only templates that reference ENV.* secrets go through the vault.
    # pass-cli run scrubs the PAT from the child env, and masks secrets on
    # stdout — which is why every render writes with --output instead of a
    # shell redirect.
    # Match the Proton Pass user units' filesystem key provider; the default
    # kernel keyring is process-scoped and causes cross-context force-logouts.
    export PROTON_PASS_KEY_PROVIDER="${PROTON_PASS_KEY_PROVIDER:-fs}"
    render=()
    env_flag=()
    pass_files=()
    grep -q 'ENV\.HF_TOKEN' "$tpl" && pass_files+=(secrets/hf.env) || true
    grep -q 'ENV\.DNS_ADMIN_PASSWORD' "$tpl" && pass_files+=(secrets/technitium.env) || true
    if [ ${#pass_files[@]} -gt 0 ]; then
        env_file_args=()
        for pf in "${pass_files[@]}"; do env_file_args+=(--env-file "$pf"); done
        render=(pass-cli run "${env_file_args[@]}" --)
        env_flag=(--env)
        "${render[@]}" true || {
            echo "pass-cli could not resolve: ${pass_files[*]}" >&2
            echo '  broken session?  pass-cli logout --force && pass-cli login' >&2
            echo '  (log in interactively; never pass an expanded --pat token on a command line)' >&2
            echo '  wrong reference? check those files (pass://vault/item/field)' >&2
            exit 1
        }
    fi

    "${render[@]}" minijinja-cli --config-file minijinja.toml "${env_flag[@]}" \
        --define host="{{host}}" --output "$bu" "$tpl" secrets/inventory.toml

    # install.env is plain install metadata (device ids) with no vault secrets,
    # so it renders without pass-cli even when the .bu template needs the token.
    env_file="hosts/{{host}}/install.env"
    if [ -f "$env_file.j2" ]; then
        minijinja-cli --config-file minijinja.toml \
            --define host="{{host}}" --output "$env_file" "$env_file.j2" secrets/inventory.toml
    fi

    # --files-dir lets Butane embed host-owned local files (contents.local)
    # from hosts/<host>/ without inlining them in the template. The container
    # sees the host dir mounted at /config.
    if command -v butane >/dev/null; then
        butane -sp --files-dir "hosts/{{host}}" --output "$ign" "$bu"
    else
        podman run --rm \
            --volume "$PWD/hosts/{{host}}:/config:z" \
            quay.io/coreos/butane:latest@sha256:d8624c412988678b03b3f24a0129057cc7504328f148471414c44bd25c286816 \
            --files-dir /config --output "/config/{{host}}.ign" "/config/{{host}}.bu"
    fi

# Validate the built Ignition config
# Uses a local validator when present, else the ignition-validate container.
[group('CoreOS')]
validate host: (build host)
    #!/usr/bin/env bash
    set -euo pipefail
    ign="hosts/{{host}}/{{host}}.ign"
    if command -v ignition-validate >/dev/null; then
        ignition-validate "$ign"
    else
        podman run --rm -i quay.io/coreos/ignition-validate:release@sha256:3b21a2271b4cfe295bc5fea25f61ab732d0578654863971013fb47a528ca836a - < "$ign"
    fi
    echo "{{host}}.ign is valid Ignition"

# Render the shared general Ignition config for the live-USB first install.
# Hostless on purpose: no `--define host`, only `[defaults] ssh_keys` plus a
# marker file. No host-specific settings leak into the first install; the
# follow-up `just reprovision <host>` applies hosts/<host>/<host>.ign.
# Uses local butane/ignition-validate when present, else their containers.
[group('CoreOS')]
[doc('build the shared general Ignition config for first install')]
build-general:
    #!/usr/bin/env bash
    set -euo pipefail
    [ -f secrets/inventory.toml ] || {
        echo "missing secrets/inventory.toml"
        echo "  cp inventory/inventory.toml.example secrets/inventory.toml   # then fill it in"
        exit 1
    }
    python3 scripts/check_repo.py --inventory
    mkdir -p artifacts/general
    bu="artifacts/general/general.bu"
    ign="artifacts/general/general.ign"
    minijinja-cli --config-file minijinja.toml \
        --output "$bu" shared/ignition/general.bu.j2 secrets/inventory.toml

    if command -v butane >/dev/null; then
        butane --output "$ign" "$bu"
    else
        podman run --rm \
            --volume "$PWD/artifacts/general:/config:z" \
            quay.io/coreos/butane:latest@sha256:d8624c412988678b03b3f24a0129057cc7504328f148471414c44bd25c286816 \
            --output /config/general.ign /config/general.bu
    fi

    if command -v ignition-validate >/dev/null; then
        ignition-validate "$ign"
    else
        podman run --rm -i quay.io/coreos/ignition-validate:release@sha256:3b21a2271b4cfe295bc5fea25f61ab732d0578654863971013fb47a528ca836a - < "$ign"
    fi
    echo "$ign is valid Ignition"

# Serve only general.ign over HTTP bound to hosts.laptop.ip (never 0.0.0.0).
# Used once during first install so the target's live environment can fetch the
# general Ignition. Kexec reprovisioning needs no HTTP server.
[group('CoreOS')]
[doc('serve general.ign over HTTP on the LAN for first install')]
serve-general port="8000":
    #!/usr/bin/env bash
    set -euo pipefail
    ip=$(just ip laptop)
    [ -n "$ip" ] || { echo "set hosts.laptop.ip in secrets/inventory.toml"; exit 1; }
    port="{{port}}"

    just build-general
    serve="artifacts/general/serve"
    rm -rf "$serve"
    mkdir -p "$serve"
    cp artifacts/general/general.ign "$serve/general.ign"

    echo
    echo "serving the general Ignition over HTTP (Ctrl-C to stop):"
    echo "  http://$ip:$port/general.ign"
    echo "  directory: $serve (contains only general.ign)"
    echo
    echo "firewall (LAN-only, runtime rule; lost on reboot/reload):"
    echo "  sudo firewall-cmd --add-rich-rule='rule family=\"ipv4\" source address=\"${ip%.*}.0/24\" port port=\"$port\" protocol=\"tcp\" accept'"
    echo
    exec python3 -m http.server "$port" --bind "$ip" --directory "$serve"

# Print the exact first-install commands for a blank host: boot a stock live
# USB, run coreos-installer install against the system disk with the general
# Ignition URL, then follow up with kexec reprovisioning.
[group('CoreOS')]
[doc('print first-install commands for a blank host (live USB + general Ignition)')]
first-install host:
    #!/usr/bin/env bash
    set -euo pipefail
    laptop=$(just ip laptop)
    [ -n "$laptop" ] || { echo "set hosts.laptop.ip in secrets/inventory.toml"; exit 1; }
    host_ip=$(just ip "{{host}}" 2>/dev/null || true)
    [ -n "$host_ip" ] || host_ip="<host-ip>"
    dev=$(just disk "{{host}}" system)
    [ -n "$dev" ] || { echo "set hosts.{{host}}.disks.system in secrets/inventory.toml"; exit 1; }
    port="8000"

    cat <<EOF
    First install {{host}} from a stock Fedora CoreOS live USB (console needed).

    1. On the laptop, build and serve the general Ignition:
         just build-general
         just serve-general $port
       Open the LAN-only firewall rule if needed:
         sudo firewall-cmd --add-rich-rule='rule family="ipv4" source address="${laptop%.*}.0/24" port port="$port" protocol="tcp" accept'

    2. Boot the stock live USB on {{host}} and, on its console, run:
         sudo coreos-installer install '$dev' \\
           --ignition-url http://$laptop:$port/general.ign \\
           --insecure-ignition

    3. Reboot. Verify SSH keys and the general marker:
         ssh core@$host_ip 'cat /etc/homelab/provisioning-stage'
       It should print 'general'; no hostname or storage was applied yet.

    4. Apply the host-specific Ignition via kexec:
         just reprovision {{host}}
    EOF

# Download the live kernel, initramfs, and rootfs once into artifacts/pxe and
# reuse them for every host. Signature-checked by default; ~930 MiB.
[private]
pxe-artifacts:
    #!/usr/bin/env bash
    set -euo pipefail
    pxe="artifacts/pxe"
    mkdir -p "$pxe"

    if compgen -G "$pxe/*-live-kernel.x86_64" >/dev/null \
        && compgen -G "$pxe/*-live-initramfs.x86_64.img" >/dev/null \
        && compgen -G "$pxe/*-live-rootfs.x86_64.img" >/dev/null; then
        echo "using cached live artifacts in $pxe:"
        for f in "$pxe"/*-live-kernel.x86_64 "$pxe"/*-live-initramfs.x86_64.img "$pxe"/*-live-rootfs.x86_64.img; do
            echo "  $f ($(du -h "$f" | cut -f1))"
        done
        exit 0
    fi

    # coreos-installer: local binary if present, else the release container.
    # Keep paths repo-relative so both forms agree (the container sees /data).
    if command -v coreos-installer >/dev/null; then
        coreos-installer download -f pxe -C "$pxe"
    else
        podman run --rm --pull=always --security-opt label=disable \
            --volume "$PWD:/data:z" -w /data \
            quay.io/coreos/coreos-installer:release@sha256:6f48c735dd84156672d756a9a43434e75ceea5114f128c07d680fdc3e2d6ed79 download -f pxe -C "$pxe"
    fi

    for f in "$pxe"/*-live-kernel.x86_64 "$pxe"/*-live-initramfs.x86_64.img "$pxe"/*-live-rootfs.x86_64.img; do
        [ -f "$f" ] || { echo "missing live artifact: $f"; exit 1; }
    done
    echo "live artifacts are cached in $pxe (~930 MiB total)"

# Purge cached live artifacts and per-host kexec initrds. Footprint:
# ~930 MiB shared pxe cache + ~1 GiB per host kexec initrd.
[group('CoreOS')]
[doc('purge cached pxe/kexec/iso artifacts (free disk or refresh images)')]
clean-artifacts:
    #!/usr/bin/env bash
    set -euo pipefail
    for d in artifacts/pxe artifacts/kexec artifacts/iso; do
        if [ -e "$d" ]; then
            echo "removing $d"
            rm -rf "$d"
        fi
    done
    echo "artifact caches removed (pxe ~930 MiB, kexec ~1 GiB per host, iso ~1 GiB if used)"

# Build the variant-A kexec initrd for <host>: a customized live initramfs
# with INSTALL_DEV + <host>.ign baked in, followed by the live rootfs
# concatenated so no rootfs HTTP server is needed.
# Depends on build so a standalone run cannot use a missing/stale host .ign.
[private]
kexec-initrd host: (build host)
    #!/usr/bin/env bash
    set -euo pipefail
    env="hosts/{{host}}/install.env"
    [ -f "$env" ] || { echo "missing $env — no install.env.j2 template for {{host}}?"; exit 1; }
    # shellcheck disable=SC1090
    source "$env"
    : "${INSTALL_DEV:?INSTALL_DEV unset in $env}"

    pxe="artifacts/pxe"
    kernel=$(ls "$pxe"/*-live-kernel.x86_64 | head -n1)
    initramfs=$(ls "$pxe"/*-live-initramfs.x86_64.img | head -n1)
    rootfs=$(ls "$pxe"/*-live-rootfs.x86_64.img | head -n1)
    [ -f "$kernel" ] && [ -f "$initramfs" ] && [ -f "$rootfs" ] \
        || { echo "live artifacts missing in $pxe; run 'just pxe-artifacts'"; exit 1; }

    dir="artifacts/kexec/{{host}}"
    mkdir -p "$dir"
    rm -f "$dir/initramfs.img" "$dir/initrd.img" "$dir/initrd.img.tmp"

    # coreos-installer: local binary if present, else the release container.
    # Keep paths repo-relative so both forms agree (the container sees /data).
    if command -v coreos-installer >/dev/null; then
        coreos-installer pxe customize \
            --dest-device "$INSTALL_DEV" \
            --dest-ignition "hosts/{{host}}/{{host}}.ign" \
            -o "$dir/initramfs.img" \
            "$initramfs"
    else
        podman run --rm --pull=always --security-opt label=disable \
            --volume "$PWD:/data:z" -w /data \
            quay.io/coreos/coreos-installer:release@sha256:6f48c735dd84156672d756a9a43434e75ceea5114f128c07d680fdc3e2d6ed79 pxe customize \
            --dest-device "$INSTALL_DEV" \
            --dest-ignition "hosts/{{host}}/{{host}}.ign" \
            -o "$dir/initramfs.img" \
            "$initramfs"
    fi

    cat "$dir/initramfs.img" "$rootfs" > "$dir/initrd.img.tmp"
    mv "$dir/initrd.img.tmp" "$dir/initrd.img"
    echo "built $dir/initramfs.img ($(du -h "$dir/initramfs.img" | cut -f1))"
    echo "built $dir/initrd.img ($(du -h "$dir/initrd.img" | cut -f1))"

# Reprovision <host> via kexec + embedded-rootfs live environment.
#
# Requires console access (physical or serial) on the host: there is no
# firmware fallback after `kexec -e`. Set CONSOLE_CONFIRMED=1 to skip the
# interactive confirmation.
#
# Safety gate: INSTALL_DEV and the inventory paths are normalized with
# `realpath -e` before comparing; INSTALL_DEV must match disks.system when
# present and must never resolve to protected disks (disks.models, disks.data).
#
# The general marker file is deliberately absent from this host-specific
# install; verify asserts it is gone.
[group('CoreOS')]
[doc('reprovision <host> via kexec + embedded rootfs (requires console access)')]
reprovision host service="":
    #!/usr/bin/env bash
    set -euo pipefail

    # 0. Console access is mandatory: no firmware fallback after kexec -e.
    if [ "${CONSOLE_CONFIRMED:-}" != "1" ]; then
        reply=""
        if [ -r /dev/tty ] && [ -w /dev/tty ]; then
            printf 'Console access (physical or serial) is mandatory: no firmware fallback after kexec -e.\nType "console" to confirm: '
            read -r reply </dev/tty || reply=""
        fi
        if [ "$reply" != "console" ]; then
            echo "aborting: confirm console access and re-run (or set CONSOLE_CONFIRMED=1)" >&2
            exit 1
        fi
    fi

    ip=$(just ip "{{host}}")
    [ -n "$ip" ] || { echo "set hosts.{{host}}.ip in secrets/inventory.toml"; exit 1; }

    env="hosts/{{host}}/install.env"
    [ -f "$env" ] || { echo "missing $env — run 'just build {{host}}' to render it from install.env.j2"; exit 1; }
    # shellcheck disable=SC1090
    source "$env"
    : "${INSTALL_DEV:?INSTALL_DEV unset in $env}"

    # 1. Safety gate: normalize INSTALL_DEV and the inventory paths on the
    # target host (the by-id paths only resolve there) before comparing.
    sys_inv=$(just disk "{{host}}" system)
    models_inv=$(just disk "{{host}}" models)
    data_inv=$(just disk "{{host}}" data)
    echo "safety gate on {{host}} ($ip)..."
    ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new \
        core@"$ip" "bash -s -- '$INSTALL_DEV' '$sys_inv' '$models_inv' '$data_inv'" <<'REMOTE'
    set -euo pipefail
    dev="$1"; sys="$2"; models="$3"; data="$4"
    dev_real=$(realpath -e "$dev") \
        || { echo "safety gate: INSTALL_DEV '$dev' does not resolve on host"; exit 1; }
    if [ -n "$sys" ]; then
        sys_real=$(realpath -e "$sys") \
            || { echo "safety gate: inventory system disk '$sys' does not resolve on host"; exit 1; }
        [ "$dev_real" = "$sys_real" ] \
            || { echo "safety gate: INSTALL_DEV '$dev' ($dev_real) does not match inventory system '$sys' ($sys_real)"; exit 1; }
    fi
    if [ -n "$models" ]; then
        models_real=$(realpath -e "$models") \
            || { echo "safety gate: inventory models disk '$models' does not resolve on host"; exit 1; }
        [ "$dev_real" != "$models_real" ] \
            || { echo "safety gate: INSTALL_DEV '$dev' resolves to the models disk '$models' ($models_real) — refusing"; exit 1; }
    fi
    if [ -n "$data" ]; then
        data_real=$(realpath -e "$data") \
            || { echo "safety gate: inventory data disk '$data' does not resolve on host"; exit 1; }
        [ "$dev_real" != "$data_real" ] \
            || { echo "safety gate: INSTALL_DEV '$dev' resolves to the data disk '$data' ($data_real) — refusing"; exit 1; }
    fi
    echo "safety gate: INSTALL_DEV $dev -> $dev_real (not a protected data disk)"
    REMOTE

    # 2. Build + validate the host Ignition, then the live initrd.
    just build "{{host}}"
    just validate "{{host}}"
    just pxe-artifacts
    just kexec-initrd "{{host}}"

    # 3. Preflight over SSH.
    echo "preflight on {{host}} ($ip)..."
    ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new \
        core@"$ip" "bash -s -- '$INSTALL_DEV'" <<'REMOTE'
    set -euo pipefail
    dev="$1"
    command -v kexec >/dev/null || { echo "kexec missing on host"; exit 1; }
    sudo -n true || { echo "passwordless sudo is required"; exit 1; }
    [ -b "$dev" ] || { echo "install target $dev is not a block device"; exit 1; }
    mem_kb=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
    [ "${mem_kb:-0}" -ge 4194304 ] \
        || { echo "RAM too low: ${mem_kb:-0} kB < 4 GiB"; exit 1; }
    avail_kb=$(df -Pk /var/tmp | awk 'NR==2 {print $4}')
    [ "${avail_kb:-0}" -ge 1258292 ] \
        || { echo "/var/tmp too small: ${avail_kb:-0} kB free, need ~1.2 GiB"; exit 1; }
    sudo -n rm -rf /var/tmp/homelab-reprovision
    sudo -n install -d -o core -g core /var/tmp/homelab-reprovision
    echo "preflight ok: kexec, sudo, block device target, ${mem_kb:-0} kB RAM, ${avail_kb:-0} kB free in /var/tmp"
    REMOTE

    # Capture the current boot id so we can prove the host actually rebooted
    # into the fresh install rather than reconnecting to the old system.
    old_boot_id=$(ssh -n -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new \
        core@"$ip" 'cat /proc/sys/kernel/random/boot_id')

    # 4. Copy the live kernel and concatenated initrd into /var/tmp.
    kernel=$(ls artifacts/pxe/*-live-kernel.x86_64 | head -n1)
    initrd="artifacts/kexec/{{host}}/initrd.img"
    dest="/var/tmp/homelab-reprovision"
    echo "copying kernel + initrd (~$(du -m "$initrd" | cut -f1) MiB) to {{host}}:$dest (rsync --partial, no compression)..."
    rsync --partial --no-compress --progress \
        -e "ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new" \
        "$kernel" core@"$ip":"$dest/kernel"
    rsync --partial --no-compress --progress \
        -e "ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new" \
        "$initrd" core@"$ip":"$dest/initrd.img"

    # 5. Load the live kernel. A failed load changes nothing.
    echo "loading live kernel via kexec on {{host}}..."
    ssh -n -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new \
        core@"$ip" "sudo -n kexec -l $dest/kernel --initrd=$dest/initrd.img --command-line='ignition.firstboot ignition.platform.id=metal'"

    # 6. 10 s abort window. Ctrl-C runs kexec -u and leaves the host untouched.
    abort_kexec() {
        echo
        ssh -n -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new \
            core@"$ip" 'sudo -n kexec -u' || true
        echo "aborted: kexec unloaded on {{host}}; host untouched"
        exit 130
    }
    trap abort_kexec INT TERM
    echo "kexec image loaded on {{host}}; executing kexec -e in 10s."
    echo "Ctrl-C aborts (runs kexec -u). SSH host keys will change afterwards."
    sleep 10
    trap - INT TERM

    # 7. Execute, forget the old host key, wait for the fresh install.
    # The old TCP session may hang after kexec -e because the new kernel's
    # network stack never sends a FIN/RST for it; cap the client wait with
    # timeout instead of blocking until the ~15 min TCP retransmit limit.
    echo "executing kexec -e on {{host}}; live installer will run and reboot..."
    timeout 10 ssh -n -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new \
        core@"$ip" 'sudo -n kexec -e' || true

    kh="$HOME/.ssh/known_hosts"
    mkdir -p "$HOME/.ssh"
    ssh-keygen -f "$kh" -R "$ip" >/dev/null 2>&1 || true
    echo "waiting for {{host}} to leave the old system..."
    down=0
    for _ in $(seq 1 60); do
        if ! timeout 2 bash -c "exec 3<>/dev/tcp/$ip/22" 2>/dev/null; then
            down=1
            break
        fi
        sleep 1
    done
    if [ "$down" -ne 1 ]; then
        echo "warning: SSH port on $ip did not close within 60s; still waiting for a new boot id"
    fi

    echo "waiting for SSH on {{host}} to return with a new boot id..."
    deadline=$(( $(date +%s) + 1200 ))
    new_boot_id=""
    while [ "$(date +%s)" -lt "$deadline" ]; do
        # Drop any key cached for the old install or a transient live-env
        # sshd before each attempt, so accept-new learns the fresh install key.
        ssh-keygen -f "$kh" -R "$ip" >/dev/null 2>&1 || true
        if new_boot_id=$(ssh -n -o BatchMode=yes -o ConnectTimeout=5 \
            -o UserKnownHostsFile="$kh" -o StrictHostKeyChecking=accept-new \
            core@"$ip" 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null); then
            if [ -n "$new_boot_id" ] && [ "$new_boot_id" != "$old_boot_id" ]; then
                echo "SSH is back with new boot id $new_boot_id"
                break
            fi
        fi
        sleep 5
    done
    if [ -z "$new_boot_id" ] || [ "$new_boot_id" = "$old_boot_id" ]; then
        echo "timed out waiting for {{host}} to return as a fresh install" >&2
        exit 1
    fi

    # 8. Verify the fresh install.
    just verify "{{host}}" "{{service}}"

# Post-reboot verification, usable independently of reprovision.
# Checks hostname, failed units, baked service (if supplied), the current
# Fedora boot entry, kexec-tools, and absence of the general marker file.
# On ivy, also checks core's GPU groups and SELinux container_use_devices.
[group('CoreOS')]
[doc('verify a reprovisioned host (hostname, units, service, boot entry, kexec, marker)')]
verify host service="":
    #!/usr/bin/env bash
    set -euo pipefail
    ip=$(just ip "{{host}}")
    [ -n "$ip" ] || { echo "set hosts.{{host}}.ip in secrets/inventory.toml"; exit 1; }
    expected_host="{{host}}"
    svc="{{service}}"

    echo "verifying {{host}} ($ip)..."
    ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new \
        core@"$ip" "bash -s -- '$expected_host' '$svc'" <<'REMOTE'
    set -euo pipefail
    expected_host="$1"
    svc="$2"
    fail=0

    hostname=$(hostnamectl --static)
    if [ "$hostname" = "$expected_host" ]; then
        echo "ok: hostname $hostname"
    else
        echo "FAIL: hostname is '$hostname', expected '$expected_host'"
        fail=1
    fi

    failed=$(systemctl --failed --no-legend --plain 2>/dev/null || true)
    if [ -z "$failed" ]; then
        echo "ok: no failed systemd units"
    else
        echo "FAIL: failed systemd units:"
        printf '%s\n' "$failed"
        fail=1
    fi

    if [ "$expected_host" = "ivy" ]; then
        groups=$(id -nG core)
        for grp in video render; do
            if printf '%s\n' "$groups" | tr ' ' '\n' | grep -qx "$grp"; then
                echo "ok: core is in group $grp"
            else
                echo "FAIL: core is not in group $grp"
                fail=1
            fi
        done
        if getsebool container_use_devices 2>/dev/null | grep -q -- '--> on'; then
            echo "ok: SELinux container_use_devices is on"
        else
            echo "FAIL: SELinux container_use_devices is not on"
            fail=1
        fi
    fi

    if [ -n "$svc" ]; then
        # The fresh install's baked unit may still be activating when SSH first
        # comes back; wait up to 60s for it to settle.
        tries=0
        while [ "$tries" -lt 30 ]; do
            systemctl is-active --quiet "$svc" && break
            tries=$((tries + 1))
            sleep 2
        done
        if systemctl is-active --quiet "$svc"; then
            echo "ok: baked service $svc is active"
        else
            echo "FAIL: baked service $svc is not active ($(systemctl is-active "$svc" 2>&1 || true))"
            fail=1
        fi
    fi

    cur=$(sudo -n efibootmgr 2>/dev/null | sed -n 's/^BootCurrent: //p' || true)
    entry=$(sudo -n efibootmgr -v 2>/dev/null | grep "^Boot$cur" || true)
    if printf '%s\n' "$entry" | grep -Eiq 'fedora|shim|grub'; then
        echo "ok: BootCurrent $cur is a Fedora entry"
        printf '%s\n' "$entry" | sed 's/\t.*//'
    else
        echo "FAIL: BootCurrent $cur is not a Fedora entry: $entry"
        fail=1
    fi

    if command -v kexec >/dev/null; then
        echo "ok: kexec is present ($(kexec --version 2>/dev/null | head -n1))"
    else
        echo "FAIL: kexec is missing on the fresh install"
        fail=1
    fi

    if [ ! -e /etc/homelab/provisioning-stage ]; then
        echo "ok: general marker /etc/homelab/provisioning-stage is gone"
    else
        echo "FAIL: general marker /etc/homelab/provisioning-stage still exists"
        fail=1
    fi

    exit "$fail"
    REMOTE
    echo "{{host}} verification passed"
