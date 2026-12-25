#!/usr/bin/env bash
# Bootstrap shared-home user state for the devel toolbox.
#
# Layer 2 of the toolbox plan (.agent-work/plans/toolbox-devel.md): the image
# owns system packages + pinned binaries in /usr/local/bin; this script owns
# per-user state in $HOME (~/.rustup, ~/.cargo, ~/.pi, ~/.local/bin), which
# Toolbx shares with the host. dataripper adoption runs the same script in its
# own home (its OS/persistence model is still an open decision).
#
# Idempotent: safe to re-run; each step skips when its pinned state is present.
# Run inside the devel toolbox:  just bootstrap-toolbox
#
# Deliberately NOT handled here:
#   - retiring old ~/.pixi global envs (separate manual step per plan; this
#     script only warns if they are still around, never touches them)
#   - pi extension installs (`pi install ...`) and Pi auth/model configuration
#   - pass-cli: no verifiable public release channel found yet (see TODO below)

set -euo pipefail

export PATH="$HOME/.cargo/bin:$HOME/.local/bin:$PATH"

# --- pinned cargo-installed tools -------------------------------------------
# "crate version" pairs. Installed prebuilt-first via cargo-binstall (which
# verifies release checksums where the release publishes them) and falling
# back to `cargo install --locked` (crates.io checksums) when a crate has no
# matching prebuilt binary. Bump a version here, then re-run (this script
# installs when the pinned version is absent). cargo-update can manage later
# upgrades.
# Note: zellij is deliberately NOT here — it is image-owned (pinned release
# binary in the Containerfile) so the dataripper ssh -> zellij attach flow
# never depends on shared-$HOME state.
CARGO_TOOLS=(
    "panache 3.21.1"
    "bottom 0.15.0"
    "cargo-nextest 0.9.154"
    "cargo-audit 0.23.0"
    "cargo-machete 0.10.1"
    "cargo-update 22.1.7"
    "worktrunk 0.85.1"
    # Shell linting/LSP for pi-lens (shuck is the binary; shellcheck has no zsh
    # mode, shuck parses zsh natively). Routing lives in ~/.pi-lens/config.json.
    "shuck-cli 0.2.13"
    # Renders this repo's *.j2 templates (version pinned in the README too).
    "minijinja-cli 3.1.0"
)

# cargo-binstall: installs the tools above from prebuilt release binaries when
# available (much faster than compiling). Upstream publishes minisign
# signatures but no .sha256, so the artifact hash is pinned here and recorded
# in the repo; the install fails if upstream moves the artifact.
BINSTALL_VERSION="1.31.0"
BINSTALL_SHA256="de50c507b1af1c336d4d2f509af572a432a635d5555168d9990648a537ad4e1a"

# Pi: minimum acceptable version of an existing managed install. The managed
# installer self-updates, so we only run it when pi is missing or older.
PI_MIN_VERSION="1.11.0"

# --- rustup (toolchain in shared $HOME; image only bakes rustup-init) -------
if [ -x "$HOME/.cargo/bin/rustup" ]; then
    echo "skip: rustup already installed ($("$HOME/.cargo/bin/rustup" --version | head -n1))"
else
    command -v rustup-init >/dev/null 2>&1 || {
        echo "rustup-init missing (expected in /usr/local/bin from the devel image)" >&2
        exit 1
    }
    rustup-init -y --no-modify-path --profile minimal \
        --default-toolchain stable \
        --component rust-analyzer,rustfmt,clippy
fi

# --- cargo-binstall (pinned; prebuilt binaries for the tools below) ----------
# Installed into ~/.cargo/bin (created by rustup-init above), so the tools it
# installs land on the PATH this script already exports.
binstall_version=""
if command -v cargo-binstall >/dev/null 2>&1; then
    binstall_version="$(cargo-binstall --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1 || true)"
fi
if [ "$binstall_version" = "$BINSTALL_VERSION" ]; then
    echo "skip: cargo-binstall $BINSTALL_VERSION already installed"
else
    echo "installing: cargo-binstall $BINSTALL_VERSION"
    curl -fsSL -o /tmp/cargo-binstall.tgz \
        "https://github.com/cargo-bins/cargo-binstall/releases/download/v${BINSTALL_VERSION}/cargo-binstall-x86_64-unknown-linux-musl.tgz"
    echo "${BINSTALL_SHA256}  /tmp/cargo-binstall.tgz" | sha256sum -c -
    tar -xzf /tmp/cargo-binstall.tgz -C /tmp cargo-binstall
    install -m 0755 /tmp/cargo-binstall "$HOME/.cargo/bin/cargo-binstall"
    rm -f /tmp/cargo-binstall.tgz /tmp/cargo-binstall
fi

# --- cargo-installed plugins/tools -------------------------------------------
# `cargo install --list` prints "<crate> v<version>:" lines; skip when the
# pinned version is already there. Otherwise try the prebuilt binary first and
# fall back to compiling from source (crates.io checksums, --locked).
installed="$(cargo install --list 2>/dev/null || true)"
for entry in "${CARGO_TOOLS[@]}"; do
    crate="${entry% *}"
    version="${entry##* }"
    if grep -Eq "^${crate} v${version}:" <<< "$installed"; then
        echo "skip: $crate $version already installed"
        continue
    fi
    if cargo binstall --no-confirm "${crate}@${version}"; then
        echo "installed: $crate $version (prebuilt via cargo-binstall)"
    else
        echo "installing: cargo install --locked $crate@$version"
        cargo install --locked --version "$version" "$crate"
    fi
done

# --- Pi (official managed installer, user-scoped) -----------------------------
# Detection: skip when ~/.local/bin/pi exists and `pi --version` reports >=
# PI_MIN_VERSION (sort -V comparison). The managed installer owns the release
# tree under ~/.pi/agent/install/releases with a ~/.local/bin/pi symlink and
# self-updates; never npm-global, never a /usr/local/bin symlink (plan).
# Requires node/npm (provided by the image). Runs with stdin on /dev/null so
# it never blocks on a prompt; without a tty it proceeds without confirmation.
pi="$HOME/.local/bin/pi"
pi_version=""
if [ -x "$pi" ]; then
    pi_version="$("$pi" --version 2>/dev/null | head -n1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1 || true)"
fi
if [ -n "$pi_version" ] \
    && [ "$(printf '%s\n%s\n' "$PI_MIN_VERSION" "$pi_version" | sort -V | head -n1)" = "$PI_MIN_VERSION" ]; then
    echo "skip: pi $pi_version >= $PI_MIN_VERSION already managed-installed"
else
    echo "installing: Pi via official managed installer (pi.dev)"
    curl -fsSL https://pi.dev/install.sh -o /tmp/pi-install.sh
    sh /tmp/pi-install.sh </dev/null
    rm -f /tmp/pi-install.sh
fi

# --- pass-cli ------------------------------------------------------------------
# TODO(owner): pin pass-cli here once a verifiable public distribution channel
# (release URL + published checksum) is confirmed. Proton Pass CLI 2.8.2 is
# installed on the laptop, but the 2026-12-23 plan session found no public
# pinned download/checksum, so bootstrap only checks and warns — it never
# installs from an unverified source. Login itself stays interactive
# (`pass-cli login`; never an expanded --pat token on a command line).
if command -v pass-cli >/dev/null 2>&1; then
    echo "skip: pass-cli present ($(pass-cli --version 2>/dev/null | head -n1))"
else
    echo "warning: pass-cli missing — install Proton Pass CLI manually (see TODO in this script)" >&2
fi

# --- leftover pixi global envs (retirement is a separate manual step) ---------
if [ -d "$HOME/.pixi/envs" ]; then
    echo "note: ~/.pixi global envs still exist; retiring them is a separate manual step (plan)"
fi

echo "bootstrap complete"
