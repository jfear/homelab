# toot — always-on network services (Lenovo M720q)

Fedora CoreOS / uCoreOS. The one machine that must never be down, so changes go
through Ignition where possible and quadlets for services.

## Current state

Installed and up (2026-12): `fedora-coreos:stable` 45.20261118.3.1, kernel
7.2.11-300.fc45.x86_64, NIC `enp0s31f6`, MAC and IP from `secrets/inventory.toml`
(gitignored). Secure Boot is **disabled** in firmware setup. Nothing else
deployed yet beyond the baked-in `uptime-kuma` quadlet below; `toot.bu.j2`
is otherwise still a stub.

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

## Baked-in system quadlet: uptime-kuma

First service, and the reference example for provisioning quadlets rather than
syncing them. `toot.bu.j2` writes
`/etc/containers/systemd/uptime-kuma.container` (mode 0644); Podman's systemd
generator turns it into `uptime-kuma.service` at boot. It is **rootful**, so it
starts from the system manager with no `core` login session and no
`loginctl enable-linger`. Data lives in the Podman volume `uptime-kuma-data`
(`/app/data` inside the container).

```sh
just build toot && just validate toot      # render + check locally
just reprovision toot                      # bake it in
ssh core@toot systemctl status uptime-kuma.service
ssh core@toot journalctl -u uptime-kuma -f
# http://<toot ip>:3001 — first visit sets the admin password
```

Changing it means editing `toot.bu.j2` and reprovisioning: Ignition is
first-boot only. `just sync toot` does **not** touch `/etc/containers/systemd`,
so the two channels don't fight. The image is pinned by digest; update it by
editing the `Image=` line (the digest is the multi-arch index digest from
`docker.io/louislam/uptime-kuma:2`).

## Conventions

- `quadlets/{networks,volumes,containers,pods}/` mirrors
  `~/.config/containers/systemd/`. `just sync toot` pushes it.
- Services that should survive reboot get `[Install] WantedBy=default.target`.
- Always-on services that must start without a login session go in
  `toot.bu.j2` instead: `storage.files` at `/etc/containers/systemd/<name>.container`
  (rootful) with `[Install] WantedBy=multi-user.target`. Rootless baked units
  would go in `/etc/containers/systemd/users/` and still need lingering.
- Shared units used by toot *and* another host live in `shared/quadlets/` and
  are copied into this tree (or symlinked) at sync time — decide once you have
  a second host that needs them.
- Anything with a secret uses `EnvironmentFile=` pointing at a host-only file,
  or systemd `Credential=`.
