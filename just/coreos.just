# Butane -> Ignition for CoreOS hosts.
# Built .ign files are gitignored: they are artifacts, not source.

# Render <host>/<host>.bu.j2 (+ install.env.j2) and build <host>.ign from it.
# .bu, install.env and .ign are generated artifacts, gitignored.
# Hosts whose template references ENV.HF_TOKEN render through Proton Pass, so
# the token reaches minijinja as HF_TOKEN and nothing else does.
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

    # Only hosts that reference the token go through the vault. pass-cli run
    # scrubs the PAT from the child env, and masks secrets on stdout — which is
    # why every render writes with --output instead of a shell redirect.
    render=()
    env_flag=()
    if grep -q 'ENV\.HF_TOKEN' "$tpl"; then
        render=(pass-cli run --env-file secrets/hf.env --)
        env_flag=(--env)
        "${render[@]}" true || {
            echo "pass-cli could not resolve secrets/hf.env." >&2
            echo '  broken session?  pass-cli logout --force && pass-cli login --pat "$PROTON_PASS_PERSONAL_ACCESS_TOKEN"' >&2
            echo "  wrong reference? check secrets/hf.env (pass://vault/item/field)" >&2
            exit 1
        }
    fi

    "${render[@]}" minijinja-cli --config-file minijinja.toml "${env_flag[@]}" \
        --define host="{{host}}" --output "$bu" "$tpl" secrets/inventory.toml

    env_file="hosts/{{host}}/install.env"
    if [ -f "$env_file.j2" ]; then
        "${render[@]}" minijinja-cli --config-file minijinja.toml "${env_flag[@]}" \
            --define host="{{host}}" --output "$env_file" "$env_file.j2" secrets/inventory.toml
    fi

    if command -v butane >/dev/null; then
        butane --output "$ign" "$bu"
    else
        podman run --rm \
            --volume "$PWD/hosts/{{host}}:/config:z" \
            quay.io/coreos/butane:latest \
            --output "/config/{{host}}.ign" "/config/{{host}}.bu"
    fi

# Validate the built Ignition config
# Uses a local validator when present, else the ignition-validate container.
validate host: (build host)
    #!/usr/bin/env bash
    set -euo pipefail
    ign="hosts/{{host}}/{{host}}.ign"
    if command -v ignition-validate >/dev/null; then
        ignition-validate "$ign"
    else
        podman run --rm -i quay.io/coreos/ignition-validate:release - < "$ign"
    fi
    echo "{{host}}.ign is valid Ignition"

# Serve <host>'s Ignition config and live PXE artifacts over HTTP.
#
# This is the reprovisioning channel: boot media must come from *outside* the
# installed system (iPXE, or a live ISO/USB); Ignition is first-boot only.
# With hosts/<host>/install.env present, this also bakes INSTALL_DEV + the
# host's Ignition into a per-host initramfs and writes <host>.ipxe; booting
# that script installs unattended. Without it, only the .ign is served.
# artifacts/ is gitignored; the shared PXE download is reused across hosts.
[doc('serve Ignition + live PXE artifacts over HTTP (reprovisioning)')]
serve-ignition host port="8000":
    #!/usr/bin/env bash
    set -euo pipefail

    ip=$(just ip laptop)
    [ -n "$ip" ] || { echo "set hosts.laptop.ip in secrets/inventory.toml"; exit 1; }
    port="{{port}}"

    # coreos-installer: local binary if present, else the release container.
    # Keep paths repo-relative so both forms agree (the container sees /data).
    ci() {
        if command -v coreos-installer >/dev/null; then
            coreos-installer "$@"
        else
            podman run --rm --pull=always --security-opt label=disable \
                --volume "$PWD:/data:z" -w /data \
                quay.io/coreos/coreos-installer:release "$@"
        fi
    }

    pxe="artifacts/pxe"
    serve="artifacts/serve/{{host}}"
    mkdir -p "$pxe" "$serve"
    # Never serve a script or custom initrd left over from a previous run.
    rm -f "$serve/{{host}}.ipxe" "$serve/initramfs.img"

    # 1. The host's Ignition config.
    just build "{{host}}"
    cp "hosts/{{host}}/{{host}}.ign" "$serve/{{host}}.ign"

    # 2. Live PXE artifacts: kernel + initramfs + rootfs (~930 MiB).
    #    Downloaded once into artifacts/pxe and reused by every host.
    if ! compgen -G "$pxe/*-live-kernel.*" >/dev/null; then
        ci download -f pxe -C "$pxe"
    fi
    kernel=$(ls "$pxe"/*-live-kernel.* | head -n1)
    initramfs=$(ls "$pxe"/*-live-initramfs.* | head -n1)
    rootfs=$(ls "$pxe"/*-live-rootfs.* | head -n1)
    ln -sfn "$(realpath "$kernel")" "$serve/$(basename "$kernel")"
    ln -sfn "$(realpath "$initramfs")" "$serve/$(basename "$initramfs")"
    ln -sfn "$(realpath "$rootfs")" "$serve/$(basename "$rootfs")"

    # 3. Unattended install: bake device + Ignition into a per-host initramfs.
    #    pxe customize prints the kernel args it requires; they are added below.
    if [ -f "hosts/{{host}}/install.env" ]; then
        # shellcheck disable=SC1090
        source "hosts/{{host}}/install.env"
        : "${INSTALL_DEV:?INSTALL_DEV unset in hosts/{{host}}/install.env}"
        ci pxe customize \
            --dest-device "$INSTALL_DEV" \
            --dest-ignition "$serve/{{host}}.ign" \
            -o "$serve/initramfs.img" "$initramfs"
        initrd="initramfs.img"
        kargs="ignition.firstboot ignition.platform.id=metal"
        # iPXE loads kernel + initramfs; rootfs is fetched via rootfs_url.
        {
            echo "#!ipxe"
            echo "# generated by just serve-ignition {{host}}"
            echo "dhcp"
            echo "set base http://$ip:$port"
            echo "kernel \${base}/$(basename "$kernel") initrd=main coreos.live.rootfs_url=\${base}/$(basename "$rootfs") $kargs"
            echo "initrd --name main \${base}/$initrd"
            echo "boot"
        } > "$serve/{{host}}.ipxe"
    else
        echo "warning: hosts/{{host}}/install.env missing; no unattended iPXE script generated."
        echo "         add hosts.{{host}}.disks.system to secrets/inventory.toml and an"
        echo "         install.env.j2 template to serve an auto-install initramfs."
    fi

    echo
    echo "serving {{host}} over HTTP (Ctrl-C to stop):"
    echo "  ignition: http://$ip:$port/{{host}}.ign"
    if [ -f "$serve/{{host}}.ipxe" ]; then
        echo "  iPXE:     http://$ip:$port/{{host}}.ipxe"
    fi
    echo "  kernel:   http://$ip:$port/$(basename "$kernel")"
    echo "  rootfs:   http://$ip:$port/$(basename "$rootfs")"
    echo "  initrd:   http://$ip:$port/${initrd:-$(basename "$initramfs")}"
    echo
    echo "firewall (LAN-only, runtime rule; lost on reboot/reload):"
    echo "  sudo firewall-cmd --add-rich-rule='rule family=\"ipv4\" source address=\"${ip%.*}.0/24\" port port=\"$port\" protocol=\"tcp\" accept'"

    exec python3 -m http.server "$port" --bind "$ip" --directory "$serve"

# Build a per-host iPXE EFI binary with the boot script embedded.
#
# The embedded script DHCPs and then chains to the <host>.ipxe served by
# `just serve-ignition <host>`, so the EFI binary only needs the laptop's IP
# baked in. Built from upstream iPXE in a container (no host toolchain needed).
# Output: artifacts/ipxe/<host>.efi (gitignored, cached; rebuild after an
# inventory IP change).
[doc('build per-host iPXE EFI binary with embedded boot script')]
ipxe-efi host:
    #!/usr/bin/env bash
    set -euo pipefail

    laptop=$(just ip laptop)
    [ -n "$laptop" ] || { echo "set hosts.laptop.ip in secrets/inventory.toml"; exit 1; }

    dir="artifacts/ipxe"
    mkdir -p "$dir"
    base="http://$laptop:8000"
    # Embedded script: DHCP, then chain to the per-host script served over HTTP.
    # `|| shell` keeps a failed chain from hanging at a blank screen.
    # (printf, not a heredoc: just recipe bodies must stay indented.)
    {
        printf '#!ipxe\n'
        printf 'echo iPXE %s: fetching %s/%s.ipxe\n' '{{host}}' "$base" '{{host}}'
        printf 'dhcp || shell\n'
        printf 'chain %s/%s.ipxe || shell\n' "$base" '{{host}}'
    } > "$dir/{{host}}.ipxe"

    podman run --rm --network host \
        --env HOST={{host}} \
        --volume "$PWD/$dir:/out:z" \
        quay.io/fedora/fedora:45 bash -c '
        set -euo pipefail
        dnf -y -q install gcc make perl binutils git xz-devel >/dev/null
        cd /tmp && rm -rf ipxe && git clone -q --depth 1 https://github.com/ipxe/ipxe
        cd ipxe/src
        make -s bin-x86_64-efi/ipxe.efi EMBED=/out/$HOST.ipxe
        cp bin-x86_64-efi/ipxe.efi /out/$HOST.efi
        '

    echo "built $dir/{{host}}.efi (embedded script: $dir/{{host}}.ipxe)"

# Reprovision <host> unattended: install the iPXE EFI binary on the ESP, create
# the UEFI entry (once), set BootNext one-shot, and reboot. The machine boots
# iPXE -> fetches <host>.ipxe -> live kernel + customized initrd -> installer
# runs and reboots into the fresh install. BootNext is consumed, so a failure
# falls back to the normal CoreOS entry.
#
# Preconditions: `just serve-ignition <host>` is running and reachable from the
# host, hosts/<host>/install.env has INSTALL_DEV (+ INSTALL_ESP).
[doc('unattended reprovision via iPXE: install EFI on ESP, BootNext, reboot')]
reprovision host:
    #!/usr/bin/env bash
    set -euo pipefail

    ip=$(just ip "{{host}}")
    laptop=$(just ip laptop)
    [ -n "$ip" ] || { echo "set hosts.{{host}}.ip in secrets/inventory.toml"; exit 1; }
    [ -n "$laptop" ] || { echo "set hosts.laptop.ip in secrets/inventory.toml"; exit 1; }

    env="hosts/{{host}}/install.env"
    [ -f "$env" ] || { echo "missing $env — run 'just build {{host}}' to render it from install.env.j2"; exit 1; }
    # shellcheck disable=SC1090
    source "$env"
    : "${INSTALL_DEV:?INSTALL_DEV unset in $env}"
    esp="${INSTALL_ESP:-${INSTALL_DEV}-part2}"

    efibin="artifacts/ipxe/{{host}}.efi"
    if [ ! -f "$efibin" ]; then
        echo "$efibin missing; building it first"
        just ipxe-efi "{{host}}"
    fi

    # The host must be able to fetch its iPXE script right now (firewall + serve).
    ssh core@"$ip" "curl -fsS -o /dev/null --max-time 5 http://$laptop:8000/{{host}}.ipxe" \
        || { echo "cannot reach http://$laptop:8000/{{host}}.ipxe from {{host}}"; \
             echo "start 'just serve-ignition {{host}}' and open the LAN-only firewall rule"; exit 1; }

    # Stage the binary on the host, then install it on the ESP and set BootNext.
    ssh core@"$ip" 'cat > ~/ipxe-efi.bin' < "$efibin"
    ssh core@"$ip" "bash -s -- '$esp' 'iPXE {{host}}'" <<'REMOTE'
    set -euo pipefail
    esp="$1"
    label="$2"
    bin="$HOME/ipxe-efi.bin"
    part="${esp##*-part}"
    disk=$(readlink -f "${esp%-part*}")

    sudo -n mkdir -p /mnt/esp
    cleanup() { sudo -n umount /mnt/esp 2>/dev/null || true; rm -f "$bin"; }
    trap cleanup EXIT
    sudo -n mount "$esp" /mnt/esp
    sudo -n install -D -m 0644 "$bin" /mnt/esp/EFI/ipxe/ipxe.efi
    sync
    sudo -n umount /mnt/esp

    # Find a *valid* entry for our label: one whose device path actually points
    # at \EFI\ipxe\ipxe.efi. The firmware may rewrite a file-path entry into a
    # bare vendor path (VenHw) once the file disappears (the installer formats
    # the ESP, so EFI/ipxe/ipxe.efi is gone after every reprovision). Such a
    # stale entry must not be reused for BootNext: delete it and create fresh.
    entries=$(sudo -n efibootmgr | sed -n "s/^Boot\([0-9A-F]\{4\}\)\* $label[[:space:]].*/\1/p")
    num=""
    for n in $entries; do
        if sudo -n efibootmgr -v | grep -F "Boot$n* $label" | grep -qF 'ipxe.efi'; then
            num="$n"; break
        fi
        sudo -n efibootmgr -b "$n" -B >/dev/null
    done
    if [ -z "$num" ]; then
        sudo -n efibootmgr -c -d "$disk" -p "$part" -L "$label" -l '\EFI\ipxe\ipxe.efi' >/dev/null
        num=$(sudo -n efibootmgr | sed -n "s/^Boot\([0-9A-F]\{4\}\)\* $label[[:space:]].*/\1/p" | head -n1)
        sudo -n efibootmgr -v | grep -F "Boot$num* $label" | grep -qF 'ipxe.efi' \
            || { echo "created '$label' entry $num does not point at ipxe.efi"; exit 1; }
    fi
    [ -n "$num" ] || { echo "could not find/create the '$label' UEFI entry"; exit 1; }

    # efibootmgr -c puts the new entry first in BootOrder. Keep the normal
    # CoreOS entry as the default; iPXE is only ever reached via BootNext
    # (one-shot, consumed on next boot) or the F12 menu.
    order=$(sudo -n efibootmgr | sed -n 's/^BootOrder: //p')
    rest=$(echo "$order" | tr ',' '\n' | grep -vx "$num" | paste -sd, -)
    sudo -n efibootmgr -o "${rest:+$rest,}$num" >/dev/null

    sudo -n efibootmgr -n "$num"
    echo "BootNext -> $num ($label, HD path to EFI/ipxe/ipxe.efi)"
    echo "ESP $(basename "$esp") has EFI/ipxe/ipxe.efi"
    echo "BootOrder: $(sudo -n efibootmgr | sed -n 's/^BootOrder: //p') (iPXE last)"
    REMOTE

    echo
    echo "reprovisioning {{host}} ($ip) in 10s: iPXE -> live installer -> reboot"
    echo "Ctrl-C to abort. SSH host keys will change afterwards."
    sleep 10
    ssh core@"$ip" 'sudo -n systemctl reboot' || true
    echo "rebooting; watch the console and the serve-ignition log for fetches"
