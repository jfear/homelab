# Initial install: stock live USB + general Ignition

Use this once per machine, with a blank disk and physical console access.
Routine reprovisioning after this uses
[`reprovisioning.md`](reprovisioning.md) (kexec).

## Preconditions

- **Target and laptop on the same LAN/subnet.** The live environment DHCPs and
  must reach the laptop's HTTP port to fetch `general.ign`; without this the
  installer cannot fetch its Ignition.
- **Laptop firewall allows the HTTP port LAN-only.** The server binds to
  `hosts.laptop.ip`, but firewalld's `public` zone still blocks it. Open a
  runtime rich rule (lost on reboot/reload, which is what you want for a temp
  port):
  ```sh
  sudo firewall-cmd --add-rich-rule='rule family="ipv4" source address="<lan-subnet>" port port="8000" protocol="tcp" accept'
  sudo firewall-cmd --list-rich-rules
  ```
  Do not use `--add-port=8000/tcp` (opens to every source). Add `--permanent`
  only if you want it to survive reboots.
- **Console access on the target** (monitor/keyboard or serial) for the install
  and reboots.
- **Inventory prerequisites:** `hosts.<host>.ip`, `hosts.<host>.disks.system`,
  and `[defaults] ssh_keys` in `secrets/inventory.toml`. `just first-install
  <host>` prints the exact commands from the inventory.

## 1. Build and serve the general Ignition

```sh
just build-general          # shared/ignition/general.bu.j2 -> artifacts/general/general.ign
just serve-general 8000     # binds hosts.laptop.ip; Ctrl-C stops it
```

The served directory contains **only** `general.ign`. The general Ignition is
deliberately minimal: the `core` user, the public keys from
`[defaults] ssh_keys`, and `/etc/homelab/provisioning-stage` containing
`general`. It has no hostname, storage, kernel args, or host-specific units.

Open the LAN-only firewall rule shown by the recipe (see Preconditions).

`just first-install <host>` prints the same steps with the host's system-disk
path, general Ignition URL, marker check, and follow-up command.

## 2. Boot a stock live USB

Download a stock Fedora CoreOS live ISO (or use your existing live USB), verify
the USB device carefully, and write it:

```sh
coreos-installer download -f iso -C artifacts/iso
# Identify the USB device first (e.g. lsblk); it is usually /dev/sdX.
sudo dd if=artifacts/iso/<stock-live>.iso of=/dev/sdX bs=4M status=progress conv=fsync
```

A custom `live-iso` recipe (stock live ISO + `--live-ignition` for SSH in the
live environment) is deferred. It is not needed for console first install; see
[`../research/03-install-artifacts.md`](../research/03-install-artifacts.md).

Boot the target from the USB and pick the live entry in the firmware boot order
or boot menu.

## 3. Run `coreos-installer install` on the target console

```sh
sudo coreos-installer install '<system-disk-by-id>' \
  --ignition-url http://<laptop-ip>:8000/general.ign \
  --insecure-ignition
```

Use the exact command printed by `just first-install <host>`. `--insecure-ignition`
allows the HTTP URL; it is **not** `--insecure` (which skips image signatures).

### Why not `iso customize --dest-ignition`?

`coreos-installer iso customize --dest-ignition general.ign` (without
`--dest-device`) sets an installer config with `ignition-file` and causes the
installer to auto-run. With no destination device, `coreos-installer install`
exits with `destination device must be specified`. A general ISO with a
destination Ignition therefore cannot be used for a manual install; the general
Ignition must be passed manually via `--ignition-url`.

## 4. Reboot and verify the general stage

After the install finishes, reboot. From the laptop:

```sh
ssh core@<host-ip> 'cat /etc/homelab/provisioning-stage'
```

It should print `general`. SSH keys from `[defaults] ssh_keys` work, no
hostname/storage was applied, and no host-specific units are present. (The host
still has the live/default hostname until the host Ignition is applied.)

## 5. Apply the host-specific Ignition with kexec

```sh
just reprovision <host>
# optional built-in service check:
just reprovision <host> <service>
```

This builds `hosts/<host>/<host>.ign`, builds the customized live initrd with
embedded rootfs, copies it over SSH, and kexecs into the live installer. After
reboot, it forgets the old host key and runs `just verify <host> [service]`:
hostname, failed units, baked service, Fedora boot entry, `kexec` present, and
the general marker gone.

## Stop the server

Stop `just serve-general` (Ctrl-C) and leave the firewall rule or remove it:

```sh
sudo firewall-cmd --remove-rich-rule='rule family="ipv4" source address="<lan-subnet>" port port="8000" protocol="tcp" accept'
```

Routine reprovisioning needs no HTTP server and no firewall rule.
