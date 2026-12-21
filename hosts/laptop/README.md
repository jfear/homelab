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

`toolbox/devel/Containerfile` builds the general dev image:

```sh
podman build -t homelab-devel hosts/laptop/toolbox/devel
toolbox create -i localhost/homelab-devel:latest homelab-devel
toolbox enter homelab-devel
```

Add more under `toolbox/<name>/` as needed (e.g. a ROCm-less `rust/` or
`k8s/` toolbox). Keep them small and derived from the same base.
