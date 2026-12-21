# toot — always-on network services (Lenovo M720q)

Fedora CoreOS / uCoreOS. The one machine that must never be down, so changes go
through Ignition where possible and quadlets for services.

## Current state

Installed and up (2026-12): `fedora-coreos:stable` 45.x, NIC `enp0s31f6`, MAC
and IP from `secrets/inventory.toml` (gitignored). Secure Boot is **disabled** in
firmware setup. Nothing else deployed yet beyond the baked-in `uptime-kuma`
quadlet below; `toot.bu.j2` is otherwise still a stub.

`install.env.j2` pins the kexec install target; `just build toot` renders it to
`install.env` (gitignored):

```sh
INSTALL_DEV=/dev/disk/by-id/nvme-<disk-model>_<disk-serial>_1
```

Routine reprovisioning uses **kexec**: the recipe builds a live initrd with
`INSTALL_DEV` and `toot.ign` baked in plus the live rootfs concatenated,
copies it over SSH, and kexecs into the live installer. It does not touch the
ESP or firmware boot entries, and needs no HTTP/DHCP/TFTP server. Console access
(physical or serial) is mandatory because there is no firmware fallback after
`kexec -e`. Verified on toot end-to-end, including repeated back-to-back runs:
the fresh install has `kexec`, `uptime-kuma` active, `toot` hostname, Fedora
boot entry, and no general marker.

### Reprovision (kexec, embedded rootfs)

```sh
just build toot && just validate toot     # render + check the host Ignition
just reprovision toot uptime-kuma         # kexec, reinstall, verify
just verify toot uptime-kuma              # independent post-reboot checks
```

Details, safety gate, abort window, host-key change, and failure modes:
`docs/runbooks/reprovisioning.md`.

### First install (only for a blank disk)

Use the stock live USB + general Ignition hosted from the laptop, then apply
`toot.ign` with kexec; see `docs/runbooks/initial-install.md` and
`just first-install toot`.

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
just reprovision toot uptime-kuma          # bake it in, then verify it is active
ssh core@<toot-ip> systemctl status uptime-kuma.service
ssh core@<toot-ip> journalctl -u uptime-kuma -f
# http://<toot-ip>:3001 — first visit sets the admin password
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
