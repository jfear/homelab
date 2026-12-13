# toot — always-on network services (Lenovo M720q)

Fedora CoreOS / uCoreOS. The one machine that must never be down, so changes go
through Ignition where possible and quadlets for services.

## Current state

Installed and up (2026-12): `fedora-coreos:stable` 45.20261118.3.1, kernel
7.2.11-300.fc45.x86_64, NIC `enp0s31f6`, MAC and IP from `secrets/inventory.toml`
(gitignored). Secure Boot is **disabled** in firmware setup. Nothing else
deployed yet; `toot.bu.j2` is still a stub.

`install.env.j2` pins the install target and ESP; `just build toot` renders it
to `install.env` (gitignored):

```sh
INSTALL_DEV=/dev/disk/by-id/nvme-<disk-model>_<disk-serial>_1
INSTALL_ESP=/dev/disk/by-id/nvme-<disk-model>_<disk-serial>_1-part2
INSTALL_ESP_PART=2
```

iPXE is staged on the ESP (`EFI/ipxe/ipxe.efi`, UEFI entry `0002` "iPXE toot",
kept **last** in BootOrder so a plain reboot still boots FCOS). A reinstall
wipes the ESP and makes the firmware rewrite the entry (no path), so the
reprovision recipe deletes/recreates stale entries each run.

### Reprovision (unattended)

```sh
just ipxe-efi toot            # once, or after an inventory IP change
just serve-ignition toot 8000 # leave running; open the LAN-only firewall rule
just reprovision toot         # copies EFI, sets one-shot BootNext, reboots

Verified end-to-end on toot (2026-12-12): iPXE fetched kernel/initrd/rootfs,
installed, rebooted into FCOS 45.20261118.3.1.
```

Details and firewall rule: `docs/runbooks/reprovisioning.md`.

## Conventions

- `quadlets/{networks,volumes,containers,pods}/` mirrors
  `~/.config/containers/systemd/`. `just sync toot` pushes it.
- Services that should survive reboot get `[Install] WantedBy=default.target`.
- Shared units used by toot *and* another host live in `shared/quadlets/` and
  are copied into this tree (or symlinked) at sync time — decide once you have
  a second host that needs them.
- Anything with a secret uses `EnvironmentFile=` pointing at a host-only file,
  or systemd `Credential=`.
