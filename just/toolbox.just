# Development toolbox image (shared/toolbox/devel) and its user-state bootstrap.
# The image is the default dev environment (plan: toolbox-first); per-user
# state (rustup toolchain, cargo plugins, Pi, helpers) lives in shared $HOME
# and is installed by shared/toolbox/devel/bootstrap.sh.

# Build the shared devel toolbox image (digest-pinned fedora-toolbox base;
# pinned release binaries are sha256-verified inside the Containerfile).
[group('Toolbox')]
[doc('build the shared devel toolbox image')]
build-toolbox:
    #!/usr/bin/env bash
    set -euo pipefail
    podman build -t localhost/homelab-devel:latest shared/toolbox/devel

# Smoke-check the built image: run every baked binary's version print in a
# throwaway container. The Containerfile also smoke-checks at build time; this
# re-checks the published image without creating a toolbox.
[group('Toolbox')]
[doc('smoke-check the devel toolbox image (run baked binaries)')]
check-toolbox:
    #!/usr/bin/env bash
    set -euo pipefail
    podman run --rm localhost/homelab-devel:latest bash -ec '
        pixi --version
        uv --version
        uvx --version
        rustup-init --version
        openspec --version
        zellij --version
        starship --version
        git --version
        just --version
        rg --version
        fd --version
        bat --version
        jq --version
        node --version
        npm --version
        python3 --version
        butane --version
        ignition-validate --version
        coreos-installer --version
        chezmoi --version
        wol --version
        zsh --version
        shellcheck --version
        # clipboard providers for nvim inside zellij/SSH (dnf-managed)
        command -v xclip xsel wl-copy
    '

# Ship the devel toolbox image to a host over ssh (podman save | ssh podman
# load). Internal-only distribution for now: no registry. The image lands on
# the target under the same tag it was built with.
[group('Toolbox')]
[doc('ship the devel toolbox image to <host> over ssh (no registry)')]
push-image host:
    #!/usr/bin/env bash
    set -euo pipefail
    image="localhost/homelab-devel:latest"
    podman image exists "$image" \
        || { echo "image $image missing — run 'just build-toolbox' first"; exit 1; }
    ip=$(just ip "{{host}}")
    podman save "$image" | ssh -o StrictHostKeyChecking=accept-new "core@$ip" podman load

# Bootstrap user state inside the devel toolbox (idempotent; safe to re-run):
# rustup toolchain + cargo plugins, Pi managed install, user-local helpers.
# Creates the toolbox from the image on first run.
[group('Toolbox')]
[doc('bootstrap user state inside the devel toolbox (idempotent)')]
bootstrap-toolbox:
    #!/usr/bin/env bash
    set -euo pipefail
    image="localhost/homelab-devel:latest"
    podman image exists "$image" \
        || { echo "image $image missing — run 'just build-toolbox' first"; exit 1; }
    podman container exists homelab-devel \
        || toolbox create -i "$image" homelab-devel
    toolbox run -c homelab-devel bash "$PWD/shared/toolbox/devel/bootstrap.sh"

# Same bootstrap, on a remote host (dataripper): FCOS hosts have no repo
# checkout, so the script is piped over ssh into the toolbox on stdin.
# bootstrap.sh only writes under $HOME (no repo-relative paths, no $0), which
# is what makes the pipe safe; nothing is left on the host. Toolbx shares
# $HOME, so user state lands in the host home too (/var/home/core there).
# DETACH=1 runs it under setsid+nohup with a log in ~/Scratch instead of
# streaming: use it for a cold bootstrap (rustup + cargo builds take many
# minutes) so a dropped ssh connection does not kill the run.
[group('Toolbox')]
[doc('bootstrap user state in <host> devel toolbox over ssh (DETACH=1 logs to ~/Scratch/bootstrap.log)')]
bootstrap-remote host:
    #!/usr/bin/env bash
    set -euo pipefail
    image="localhost/homelab-devel:latest"
    container="homelab-devel"
    script="shared/toolbox/devel/bootstrap.sh"
    ip=$(just ip "{{host}}")
    remote() { ssh -o StrictHostKeyChecking=accept-new "core@$ip" "$@"; }
    if ! remote podman container exists "$container"; then
        remote podman image exists "$image" \
            || { echo "image $image missing on {{host}} — run 'just push-image {{host}}' first"; exit 1; }
        remote toolbox create -i "$image" "$container"
    fi
    if [ "${DETACH:-0}" = "1" ]; then
        remote 'install -Dm 0755 /dev/stdin ~/Scratch/bootstrap-toolbox.sh' < "$script"
        remote 'setsid nohup toolbox run -c homelab-devel bash ~/Scratch/bootstrap-toolbox.sh \
            > ~/Scratch/bootstrap.log 2>&1 < /dev/null &'
        echo "started on {{host}}; follow with: ssh core@$ip tail -f ~/Scratch/bootstrap.log"
    else
        remote "toolbox run -c $container bash -s" < "$script"
    fi
