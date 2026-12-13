# dataripper — burst dev environment (desktop)

Powerful, but **not** always on. Used as a headless development box: build
runners, databases, big compile jobs. Wake it when needed.

## Conventions

- `just wake dataripper` (Wake-on-LAN; MAC lives in gitignored
  `secrets/inventory.toml`), `just off dataripper` to shut down.
- OS is TBD. If it lands on Fedora Atomic/CoreOS, add `dataripper.bu.j2` here
  and it works with `just build/validate` like the others. Otherwise treat
  `quadlets/` as the only delivery channel.
- Nothing here should be expected to survive a reboot: this host is
  disposable/burst by design. Long-lived data belongs on toot or ivy.
