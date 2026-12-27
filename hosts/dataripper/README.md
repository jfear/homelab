# dataripper — burst dev environment (desktop)

Powerful, but **not** always on. Used as a headless development box: build
runners, databases, big compile jobs. Wake it when needed.

## Conventions

- `just wake dataripper` (Wake-on-LAN; MAC lives in gitignored
  `secrets/inventory.toml`). Add `--wait` to block until SSH answers
  (`WAKE_TIMEOUT`, default 120 s). `just off dataripper` asks for confirmation
  on the terminal; set `YES=1` in scripts.
- OS: Fedora CoreOS (decided 2026-12-23). Toolbox is preinstalled on FCOS, so
  dev tooling comes from the shared devel toolbox (`shared/toolbox/devel/`,
  see `.agent-work/plans/toolbox-devel.md`).
- Storage: the system NVMe is disposable (FCOS root and `/var` are wiped on
  reprovision). The second NVMe (d1) holds the persistent home: one GPT
  partition `core-home` formatted ext4 (label `core-home`), mounted at
  `/var/home/core`. `dataripper.bu.j2` declares the partition/filesystem with
  wipe flags off, so Ignition verifies and reuses it on every reprovision
  instead of wiping. d2/d3 (the two 4 TB HDDs) are still untouched, reserved
  for the future backup/object-store layout. Long-lived shared data still
  belongs on toot or ivy.

## Development access (zellij)

The devel toolbox image ships zellij; the intended workflow is to ssh in and
attach to a fixed zellij session that survives disconnects:

1. From the laptop, ship the image (internal-only for now, no registry):
   `just push-image dataripper` (`podman save | ssh core@<ip> podman load`).
2. From the laptop, bootstrap per-user state in dataripper's toolbox:
   `DETACH=1 just bootstrap-remote dataripper` (cold run — rustup + cargo
   builds take many minutes, so it detaches into `~/Scratch/bootstrap.log`
   and survives an ssh drop; follow it with
   `ssh core@<ip> tail -f ~/Scratch/bootstrap.log`). Idempotent: re-run any
   time, and without `DETACH=1` it streams to the terminal. dataripper has no
   repo checkout, so the recipe pipes `shared/toolbox/devel/bootstrap.sh`
   over ssh on stdin rather than copying it — the script only writes under
   `$HOME`, which is shared into the toolbox.
3. Run `dev` — defined by the dotfiles snippet `~/.config/shell/toolbox.sh`
   (dotfiles repo; sourced by zsh through `env.zsh` and by bash through
   `~/.bashrc` + `~/.bash_profile`, so it exists in the ssh login shell even
   though zsh is not installed here). It creates the toolbox if needed, then
   `toolbox run -c homelab-devel zellij attach --create dev`; `dev <cmd>` runs
   a single command in the toolbox instead.
   Ignition also deploys the equivalent script as `/usr/local/bin/dev` (from
   `shared/toolbox/devel/dev`, inlined into `dataripper.bu.j2`). The shell
   function shadows it day to day; that copy is the recovery path immediately
   after a reprovision, when dotfiles do not exist yet.
4. Disconnecting is safe **only if lingering is enabled**: the toolbox
   container runs under `user@1000.service` (rootless podman), and without
   lingering systemd stops the whole user manager (and with it conmon and
   the container — exit 143/SIGTERM) when the last SSH session closes.
   Declared in `dataripper.bu.j2` as an empty `/var/lib/systemd/linger/core`
   (exactly what `loginctl enable-linger core` creates), so it is in place
   from provisioning and survives every reprovision — no manual step:

   ```sh
   loginctl show-user core -p Linger   # check: Linger=yes
   ```

   With lingering on, the init-container watch loop keeps the container up
   and the zellij server and session survive disconnects. A host reboot
   still does not end them gently — dataripper is burst/disposable by
   design — and detached panes lose the forwarded SSH agent when the
   connection drops (see “Git access” for the deploy key).

zsh is the pane shell via the zellij config (`default_shell "/bin/zsh"`,
owned by the dotfiles repo at `~/.config/zellij/`); zsh is not installed on
the FCOS host itself. `~/.local/bin` (pi, pass-cli) is on `$PATH` via the
dotfiles zsh env, not `/etc/profile`: `zellij`/`zsh -lc` find those binaries,
plain `bash -lc` over ssh does not.

## Pi models (ivy provider)

dataripper is a pi **client of ivy** and never hosts models. pi reads
`~/.pi/agent/models.json`, whose `providers.ivy` entry points at
`http://<ivy-ip>:<port>/v1`. That file is generated on the laptop from ivy's
**active units**, and dataripper has no repo checkout, so the laptop pushes it:

- Automatic and best effort: `just serve`, `just unserve` and
  `just models-json ivy` fan out to every host in `PI_CLIENTS` (default:
  `dataripper`). An offline dataripper prints a notice and is skipped — it
  sleeps between bursts, so a sync failure must never fail a serve.
- By hand: `just pi-push dataripper` (idempotent; prints
  "already in sync" when nothing changed).
- The push renders into the client's **own** file, so providers added locally on
  dataripper survive, while a `just unserve ivy` removes `providers.ivy` there
  too. Written as temp + rename, since pi may open it at any moment.
- Opening `/model` in pi reloads the file; no pi restart is needed. Run pi from
  the toolbox (`dev`), because `node` is image-owned — `~/.local/bin/pi` exists
  on the FCOS host but has no node to run it there.

## Git access (no pass-cli here)

The Proton Pass CLI user units (dotfiles/chezmoi) stay on the **laptop**
only: on a headless box they supervise an interactive SSH agent, which is
not what dataripper needs. `shared/toolbox/devel/bootstrap.sh` still drops
the pinned `pass-cli` binary into the shared home, but it stays inert here
(no `pat.env`, no units).

- **Interactive sessions:** SSH agent forwarding — the laptop's Proton Pass
  agent rides the SSH connection, so git uses vault keys while you are
  connected. Enable `ForwardAgent yes` for dataripper in the laptop's
  `~/.ssh/config`. New zellij panes pick up the forwarded agent on
  re-attach, but anything still running when the SSH connection drops
  loses it — hence the deploy key.
- **Detached panes, build jobs, agents (anything after disconnect):** one
  GitHub deploy key. Home lives on d1 and survives reprovision, so this is
  a once-per-disk-lifetime setup:

  ```sh
  ssh-keygen -t ed25519 -f ~/.ssh/deploy_github -N '' -C dataripper
  # Add the printed public key on GitHub: repo -> Settings -> Deploy keys
  # (tick "Allow write access" only if dataripper must push).
  cat >> ~/.ssh/config <<'EOF'
  Host github.com
      IdentityFile ~/.ssh/deploy_github
      IdentitiesOnly yes
  EOF
  ```

  `gh auth login` persists the same way if you need the GitHub API, not
  just git.

## Provisioning

As Fedora CoreOS, dataripper uses the same two methods as the other hosts:

1. **First install (once, blank disk):** stock live USB + the general Ignition
   served from the laptop (`just build-general`, `just serve-general`, then
   `just first-install dataripper` prints the exact console commands). See
   `docs/runbooks/initial-install.md`.
2. **Routine reprovision (once FCOS is installed and SSH works):**
   `just reprovision dataripper` uses kexec + embedded rootfs with the
   host-specific Ignition; `just verify dataripper` checks it. See
   `docs/runbooks/reprovisioning.md`.

Current state: first install used the general Ignition, so the host has SSH
and the `general` marker under `/etc/homelab/provisioning-stage`. The
host-specific Ignition is ready: `dataripper.bu.j2` sets the hostname, SSH
keys, rootless quadlet directories, and `/usr/local/bin/dev`; `install.env.j2`
pins `INSTALL_DEV` from `hosts.dataripper.disks.system`. The persistent home
disk `data` (d1) is mounted at `/var/home/core` and reused across
reprovisions; `storage1`/`storage2` (d2/d3) are recorded in
`secrets/inventory.toml` but left untouched until the backup/object-store
layout is decided.

Render and apply it (reprovisioning needs console access):

```sh
just build dataripper && just validate dataripper
just reprovision dataripper
```
