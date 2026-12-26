# laptop — my interface into the homelab

Fedora Atomic (COSMIC). Not a server: it holds toolboxes for development and
the SSH/just tooling that drives everything else.

## Provisioning role

- The laptop serves the **general Ignition** for first installs:
  `just build-general` produces `artifacts/general/general.ign`, and
  `just serve-general` binds `python3 -m http.server` to `hosts.laptop.ip`
  (never `0.0.0.0`) and serves only `general.ign`. Open the printed LAN-only
  firewall rule for the install. `just first-install <host>` prints the exact
  commands.
- **Routine reprovisioning (kexec) needs no server, no HTTP, and no firewall
  rule.** The laptop only copies the live kernel/initrd over SSH and runs
  kexec; `just reprovision <host>` also forgets the old SSH host key after each
  reinstall.
- The custom `live-iso` recipe (stock live ISO + `--live-ignition` for SSH in
  the live environment) is deferred; console install is sufficient for first
  install.

See `docs/runbooks/initial-install.md` and `docs/runbooks/reprovisioning.md`.

## Toolboxes

The general dev image is **shared**, not laptop-specific: its definition lives
in `shared/toolbox/devel/` (Containerfile + `bootstrap.sh`) so dataripper can
adopt it later without host-specific assumptions. Build, smoke-check, and
bootstrap it with the `just` recipes:

```sh
just build-toolbox        # podman build -t localhost/homelab-devel:latest shared/toolbox/devel
just check-toolbox        # smoke-check the baked binaries in a throwaway container
just bootstrap-toolbox    # create the toolbox + install per-user state (idempotent)
toolbox enter homelab-devel
```

`dev` — defined in the dotfiles repo at `~/.config/shell/toolbox.sh` — is the
preferred entry point: it attaches to a fixed zellij session inside the toolbox
(panes and jobs survive disconnects), and `dev <cmd>` runs one command there.
The same command works over ssh on dataripper, so there is nothing host-specific
in it. `DEV_TOOLBOX`/`DEV_IMAGE`/`DEV_SESSION` override the names.

Other hosts run the same `bootstrap.sh` from the laptop: FCOS has no repo
checkout there, so `just bootstrap-remote <host>` pipes the script over ssh
into the toolbox on stdin (add `DETACH=1` for a cold run; see
`hosts/dataripper/README.md`).

The image owns system packages and pinned release binaries in `/usr/local/bin`
(pixi, uv/uvx, rustup-init, openspec); `bootstrap.sh` owns the per-user state
in shared `$HOME` (rustup toolchain, cargo plugins, Pi, helpers). See
`.agent-work/plans/toolbox-devel.md` for the layering model.

### Shell: zsh in the toolbox, not on the host

The image ships `zsh`. Note how Toolbx picks the shell: `toolbox create` and
`toolbox enter` read the *host* user's `$SHELL` (falling back to `getent
passwd`) and run that shell inside the container (see `getCurrentUserShell`
in containers/toolbox; per-container shell support is an open feature request,
containers/toolbox#908). The shell binary does **not** need to exist on the
host — toolbx only passes the string through — so zsh can live in the image
alone if you enter through a wrapper:

```sh
SHELL=/bin/zsh toolbox enter homelab-devel   # or alias it in your dotfiles
```

(The laptop currently layers zsh on the host and sets it as the default shell,
which achieves the same result; the wrapper lets you drop that layer. Dataripper
is FCOS, which preinstalls toolbox, so the same image and wrapper apply there.)

Add more under `shared/toolbox/<name>/` as needed (e.g. a ROCm-less `rust/` or
`k8s/` toolbox). Keep them small and derived from the same base.
