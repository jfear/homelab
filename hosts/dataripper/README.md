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
2. On dataripper, run `dev` — the script at `shared/toolbox/devel/dev`,
   inlined into `dataripper.bu.j2` and deployed as `/usr/local/bin/dev`.
   It creates the toolbox if needed, then
   `toolbox run -c homelab-devel zellij attach --create dev`.
3. Disconnecting is safe: toolbox containers stay running (the
   init-container watch loop), so the zellij server and session survive.
   A host reboot does not end them gently — dataripper is burst/disposable
   by design.

zsh is the pane shell via the zellij config (`default_shell "/bin/zsh"`,
owned by the dotfiles repo at `~/.config/zellij/`); zsh is not installed on
the FCOS host itself.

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
