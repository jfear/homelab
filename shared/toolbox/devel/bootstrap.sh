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

# --- pass-cli (pinned official release binary) ---------------------------------
# Proton publishes a versions manifest with per-platform sha256 hashes at
# https://proton.me/download/pass-cli/versions.json (docs:
# https://protonpass.github.io/pass-cli/get-started/installation/). The URL
# below follows the manifest's scheme for the pinned version; the download is
# verified against the pinned hash (taken from the manifest for 2.8.2), so a
# moved/tampered artifact fails the install instead of executing. Installed to
# ~/.local/bin — shared $HOME, so host and toolboxes get the same binary.
# Do NOT use `pass-cli update` (it would drift from this pin). Login stays
# interactive (`pass-cli login`; never an expanded --pat token on a command
# line); host sessions get their service-managed session via the systemd units.
PASS_CLI_VERSION="2.8.2"
case "$(uname -m)" in
    x86_64)
        pass_cli_arch="x86_64"
        pass_cli_sha256="c23dd5acb5acbc66a6a19741c2e3f36080e949c2e753e23ecf4ced95b8cbe555"
        ;;
    aarch64)
        pass_cli_arch="aarch64"
        pass_cli_sha256="ea1b91740b65e153b5bda44b1b30fab7a8a98af8be24c290cb2fcd688918e1b1"
        ;;
    *)
        pass_cli_arch=""
        ;;
esac
pass_cli="$HOME/.local/bin/pass-cli"
pass_cli_installed=""
if [ -x "$pass_cli" ]; then
    pass_cli_installed="$("$pass_cli" --version 2>/dev/null | head -n1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1 || true)"
fi
if [ "$pass_cli_installed" = "$PASS_CLI_VERSION" ]; then
    echo "skip: pass-cli $PASS_CLI_VERSION already installed"
elif [ -z "$pass_cli_arch" ]; then
    echo "warning: pass-cli $PASS_CLI_VERSION — unsupported arch $(uname -m); install manually" >&2
else
    echo "installing: pass-cli $PASS_CLI_VERSION (linux-$pass_cli_arch)"
    mkdir -p "$HOME/.local/bin"
    curl -fsSL -o /tmp/pass-cli \
        "https://proton.me/download/pass-cli/${PASS_CLI_VERSION}/pass-cli-linux-${pass_cli_arch}"
    echo "${pass_cli_sha256}  /tmp/pass-cli" | sha256sum -c -
    install -m 0755 /tmp/pass-cli "$pass_cli"
    rm -f /tmp/pass-cli
fi

# --- markdown-oxide (pinned official release binary) -------------------------
# PKM markdown language server (https://oxide.md) for the ~/Projects/pkm
# vault. Not published on crates.io (distributed via git + GitHub release
# binaries), and the release publishes no checksums, so the binary hash is
# pinned here (same approach as cargo-binstall above) — a moved artifact fails
# the install. Do NOT manage with `cargo install --git` (would drift to HEAD).
MDOX_VERSION="0.25.12"
case "$(uname -m)" in
    x86_64)
        mdox_target="x86_64-unknown-linux-gnu"
        mdox_sha256="7d85204680efd2e5a2bb2d4bb139a71ac4c4df89ad87c4eb3d87783d1bc4f54e"
        ;;
    aarch64)
        mdox_target="aarch64-unknown-linux-gnu"
        mdox_sha256="bf3b9a7c9db54ccf3b0709f8b7cfb274dc95fcceb2350c0c18fae9750c54aed5"
        ;;
    *)
        mdox_target=""
        ;;
esac
mdox="$HOME/.local/bin/markdown-oxide"
mdox_installed=""
if [ -x "$mdox" ]; then
    mdox_installed="$("$mdox" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1 || true)"
fi
if [ "$mdox_installed" = "$MDOX_VERSION" ]; then
    echo "skip: markdown-oxide $MDOX_VERSION already installed"
elif [ -z "$mdox_target" ]; then
    echo "warning: markdown-oxide $MDOX_VERSION — unsupported arch $(uname -m); install manually" >&2
else
    echo "installing: markdown-oxide $MDOX_VERSION ($mdox_target)"
    mkdir -p "$HOME/.local/bin"
    curl -fsSL -o /tmp/mdox.tar.gz \
        "https://github.com/Feel-ix-343/markdown-oxide/releases/download/v${MDOX_VERSION}/markdown-oxide-v${MDOX_VERSION}-${mdox_target}.tar.gz"
    tar -xzf /tmp/mdox.tar.gz -C /tmp
    # the tarball carries <name>-<ver>-<target>/markdown-oxide
    echo "${mdox_sha256}  /tmp/markdown-oxide-v${MDOX_VERSION}-${mdox_target}/markdown-oxide" | sha256sum -c -
    install -m 0755 "/tmp/markdown-oxide-v${MDOX_VERSION}-${mdox_target}/markdown-oxide" "$mdox"
    rm -rf /tmp/mdox.tar.gz "/tmp/markdown-oxide-v${MDOX_VERSION}-${mdox_target}"
fi

# --- gitleaks (pinned official release binary) --------------------------------
# Secret scanner used by the pkm vault's pre-commit hook and `gitleaks git`
# history audits. Go project — no crates.io path, so pinned release download
# like pass-cli. Upstream publishes checksums.txt (tarball hashes); the
# download is verified against BOTH the published file and the pin, and the
# extracted binary against its pinned hash (Containerfile zellij pattern).
GITLEAKS_VERSION="8.30.1"
case "$(uname -m)" in
    x86_64)
        gitleaks_platform="linux_x64"
        gitleaks_tar_sha256="551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb"
        gitleaks_bin_sha256="88f91962aa2f93ac6ab281d553b9e125f5197bbbce38f9f2437f7299c32e5509"
        ;;
    aarch64)
        gitleaks_platform="linux_arm64"
        gitleaks_tar_sha256="e4a487ee7ccd7d3a7f7ec08657610aa3606637dab924210b3aee62570fb4b080"
        gitleaks_bin_sha256="00e91bbe655bd7c47753e8cfe61cb76ea1a5d7e7702fe161ee40102b46b3823b"
        ;;
    *)
        gitleaks_platform=""
        ;;
esac
gitleaks_bin="$HOME/.local/bin/gitleaks"
gitleaks_installed=""
if [ -x "$gitleaks_bin" ]; then
    gitleaks_installed="$("$gitleaks_bin" version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1 || true)"
fi
if [ "$gitleaks_installed" = "$GITLEAKS_VERSION" ]; then
    echo "skip: gitleaks $GITLEAKS_VERSION already installed"
elif [ -z "$gitleaks_platform" ]; then
    echo "warning: gitleaks $GITLEAKS_VERSION — unsupported arch $(uname -m); install manually" >&2
else
    echo "installing: gitleaks $GITLEAKS_VERSION ($gitleaks_platform)"
    mkdir -p "$HOME/.local/bin"
    curl -fsSL -o /tmp/gitleaks.tar.gz \
        "https://github.com/gitleaks/gitleaks/releases/download/v${GITLEAKS_VERSION}/gitleaks_${GITLEAKS_VERSION}_${gitleaks_platform}.tar.gz"
    curl -fsSL -o /tmp/gitleaks-checksums.txt \
        "https://github.com/gitleaks/gitleaks/releases/download/v${GITLEAKS_VERSION}/gitleaks_${GITLEAKS_VERSION}_checksums.txt"
    pub="$(awk -v f="gitleaks_${GITLEAKS_VERSION}_${gitleaks_platform}.tar.gz" '$2 == f {print $1}' /tmp/gitleaks-checksums.txt)"
    [ "$pub" = "$gitleaks_tar_sha256" ] \
        || { echo "published checksum mismatch for gitleaks $gitleaks_platform: got $pub want $gitleaks_tar_sha256" >&2; exit 1; }
    echo "${gitleaks_tar_sha256}  /tmp/gitleaks.tar.gz" | sha256sum -c -
    tar -xzf /tmp/gitleaks.tar.gz -C /tmp gitleaks
    echo "${gitleaks_bin_sha256}  /tmp/gitleaks" | sha256sum -c -
    install -m 0755 /tmp/gitleaks "$gitleaks_bin"
    rm -f /tmp/gitleaks.tar.gz /tmp/gitleaks-checksums.txt /tmp/gitleaks
fi

# --- leftover pixi global envs (retirement is a separate manual step) ---------
if [ -d "$HOME/.pixi/envs" ]; then
    echo "note: ~/.pixi global envs still exist; retiring them is a separate manual step (plan)"
fi

echo "bootstrap complete"
