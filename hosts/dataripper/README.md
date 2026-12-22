# dataripper — burst dev environment (desktop)

Powerful, but **not** always on. Used as a headless development box: build
runners, databases, big compile jobs. Wake it when needed.

## Conventions

- `just wake dataripper` (Wake-on-LAN; MAC lives in gitignored
  `secrets/inventory.toml`). Add `--wait` to block until SSH answers
  (`WAKE_TIMEOUT`, default 120 s). `just off dataripper` asks for confirmation
  on the terminal; set `YES=1` in scripts.
- OS is TBD. Nothing here should be expected to survive a reboot: this host is
  disposable/burst by design. Long-lived data belongs on toot or ivy.

## Provisioning

If dataripper lands on Fedora CoreOS, it uses the same two methods as the other
hosts:

1. **First install (once, blank disk):** stock live USB + the general Ignition
   served from the laptop (`just build-general`, `just serve-general`, then
   `just first-install dataripper` prints the exact console commands). See
   `docs/runbooks/initial-install.md`.
2. **Routine reprovision (once FCOS is installed and SSH works):**
   `just reprovision dataripper` uses kexec + embedded rootfs with the
   host-specific Ignition; `just verify dataripper` checks it. See
   `docs/runbooks/reprovisioning.md`.

**Prerequisites still missing (explicitly deferred until the OS/disk is
decided):** `hosts/dataripper/dataripper.bu.j2`, `hosts/dataripper/install.env.j2`,
and `hosts.dataripper.disks.system` in `secrets/inventory.toml` (plus the
matching placeholder in `inventory/inventory.toml.example`). Add those before
dataripper's first-install/reprovision step. Until then, treat `quadlets/` as
the only delivery channel.
