# Reprovisioning CoreOS hosts via kexec

Routine reprovisioning boots a fresh Fedora CoreOS live environment from the
running host with `kexec`, lets `coreos-installer` reinstall the system disk with
the host-specific Ignition, and reboots into the fresh install. It needs no ESP
staging, no boot-variable changes, no DHCP/TFTP/HTTP boot server, and no NIC
driver table dependency.

First install of a blank machine is separate: see
[`initial-install.md`](initial-install.md).

## Preconditions

- **Console access (physical or serial) is mandatory.** There is no firmware
  fallback after `kexec -e`: a bad kernel/args or OOM hangs the machine until
  someone power-cycles it, and if the installer already started writing the old
  system is gone. `just reprovision` asks you to confirm console access unless
  `CONSOLE_CONFIRMED=1`.
- Host is running FCOS, SSH-reachable, has `kexec-tools` (`command -v kexec`),
  passwordless `sudo -n`, at least **4 GiB RAM**, and ~1.2 GiB free in
  `/var/tmp`. The recipe preflights all of these.
- `hosts/<host>/install.env` is renderable from `install.env.j2` (`just build`
  renders it) and carries only `INSTALL_DEV` (the system disk).
- `hosts.<host>.ip` and `hosts.<host>.disks.system` in
  `secrets/inventory.toml`. For ivy, `hosts.ivy.disks.models` must also be set;
  for toot/dataripper, `hosts.<host>.disks.data` must also be set, so the
  safety gate can refuse those disks.
- **ivy only:** back up `/var/mnt/models` before the first run. The models disk
  is separate and Ignition reuses it (`wipe_table: false`,
  `wipe_filesystem: false`), but verify preservation rather than trusting it.
  The current ivy Ignition also applies boot-time changes the live host does
  not have yet: `core` in `video`+`render` (via a boot-time unit that copies
  the FCOS system-group definitions into `/etc/group`), SELinux
  `container_use_devices` enabled at boot, `ttm.pages_limit=48236800`
  (no deprecated `amdgpu.gttsize`), lingering user manager, unlimited memlock,
  Gufo state/quadlet directories, and the HF token at `~/.config/hf/token`.
  Official Gufo bundles live under `/var/mnt/models/gufo/<model-id>/` and the
  legacy `/var/mnt/models/ds4` tree is kept for DS4-only models.
- **toot:** `/var/mnt/data` is a separate SATA HDD reused across reprovisions
  (`wipe_table: false`, `wipe_filesystem: false`); verify the data directory
  survives after a reprovision.

## Recipe steps

```sh
just reprovision <host> [service]
```

1. Confirms console access; then resolves `<host>`'s IP, requires
   `hosts/<host>/install.env`, and sources `INSTALL_DEV`.
2. **Safety gate:** normalizes `INSTALL_DEV` and the inventory disk paths with
   `realpath -e` before comparing. It requires a match with
   `hosts.<host>.disks.system` when present and refuses a match with
   `hosts.<host>.disks.models` or `hosts.<host>.disks.data`. Both sides come
   from the inventory, so a stale both-sides path passes equality;
   normalization catches aliases/symlinks.
3. Runs `just build <host>`, `just validate <host>`, `just pxe-artifacts`, and
   `just kexec-initrd <host>`. `kexec-initrd` depends on `build` so it cannot
   use a missing or stale host `.ign`.
4. Over SSH preflights `command -v kexec`, `sudo -n`, target block device,
   `MemTotal >= 4 GiB`, `/var/tmp` free space, and creates
   `/var/tmp/homelab-reprovision/`.
5. Copies the live kernel and `initrd.img` (~912 MiB, embedded rootfs) using
   `rsync --partial --no-compress`, so a flaky transfer can resume.
6. Loads `kexec -l <kernel> --initrd=<initrd>
   --command-line="ignition.firstboot ignition.platform.id=metal"`. Only after
   load succeeds, prints a 10 s abort window; Ctrl-C runs `kexec -u` and leaves
   the host untouched.
7. Runs `kexec -e`, forgets the old SSH host key (`ssh-keygen -R <ip>`), waits
   for SSH to return with a new boot id, then runs
   `just verify <host> [service]`.

### Artifacts

All under gitignored `artifacts/`:

- `artifacts/pxe/` — live kernel, initramfs, rootfs, shared by every host
  (~930 MiB). Downloaded once by `just pxe-artifacts`
  (`coreos-installer download -f pxe`, signature-checked).
- `artifacts/kexec/<host>/initramfs.img` (~119 MiB) — live initramfs with
  `INSTALL_DEV` + `hosts/<host>/<host>.ign` baked in.
- `artifacts/kexec/<host>/initrd.img` (~912 MiB) — customized initramfs + live
  rootfs concatenated, so no rootfs server is needed.

`just clean-artifacts` purges `artifacts/pxe`, `artifacts/kexec`, and (if ever
used) `artifacts/iso` to refresh images or reclaim space. Footprint: ~930 MiB
shared pxe cache + ~1 GiB per host kexec initrd.

## Verification

`just verify <host> [service]` is usable independently of `reprovision`:

```sh
just verify toot uptime-kuma
```

It asserts on the host:

- `hostnamectl --static` equals the host name;
- `systemctl --failed` has no failed units;
- the baked service is active when `service` is supplied;
- `BootCurrent` is a Fedora entry;
- `command -v kexec` exists on the fresh install;
- on ivy, `core` is in groups `video`+`render` and SELinux
  `container_use_devices` is on;
- `/etc/homelab/provisioning-stage` is **gone** (the general marker must not
  persist after the host-Ignition install).

## Abort window and host-key change

After `kexec -l` succeeds, the recipe waits 10 seconds before `kexec -e`.
Ctrl-C during that window runs `sudo -n kexec -u` and leaves the host untouched.
A failed `kexec -l` changes nothing.

After the install reboots, the SSH host key is new. The recipe runs
`ssh-keygen -R <ip>` before waiting and reconnects with
`StrictHostKeyChecking=accept-new`. Expect the key change on every reinstall;
if you connect manually, run `ssh-keygen -R <host-ip>` first.

## Failure modes

- **No firmware fallback:** if the live kernel does not boot or hangs, the host
  must be power-cycled and recovered with a live USB
  ([`initial-install.md`](initial-install.md)). Keep console access available.
  Consider adding `console=tty0 console=ttyS0,115200n8` to the kexec command line
  so installer progress/failure is visible on serial.
- **Install fails mid-way:** the live environment may stop at an emergency shell
  or fail to reboot. The target disk may be partially written; recover with live
  USB and re-run.
- **`/var/tmp` too small:** free space or copy to another filesystem; the host
  needs ~1.2 GiB.
- **Host has less than 4 GiB RAM:** embedded rootfs is not viable; use live USB.
- **Transfer interrupted:** `rsync --partial --no-compress` resumes; re-run the
  recipe (`kexec-initrd` is cached).
- **Wrong `INSTALL_DEV`:** catastrophic. Never bypass the safety gate. On ivy,
  the models-disk backup is mandatory before the first run; toot/dataripper
  data disks are also protected by the inventory guard.
- **Host is unbootable / SSH down:** kexec cannot help; use live USB.
- **`kexec` missing on the fresh install:** `verify` fails; install `kexec-tools`
  or reprovision via live USB. The toot back-to-back run proves the fresh FCOS
  install has it.

## Secure Boot caveat

Both ivy and toot currently have Secure Boot **disabled**, so the unsigned live
kernel/initrd works. If Secure Boot is enabled later, `kexec_load` may be
disabled by lockdown; test a signed live kernel with `kexec_file_load` on a
non-production host before relying on kexec.

## One-time ivy window

1. Record/back up `/var/mnt/models` on ivy (file manifest; external copy if
   required — the 2TB models disk cannot be duplicated locally).
2. Schedule a short inference outage and ensure physical/serial console is
   reachable.
3. `just reprovision ivy`
4. Confirm `/var/mnt/models` survived (old cockpit and DS4 bundles plus official
   Gufo bundles), the system disk was the only install target, and boot-time
   facts applied: hostname `ivy`, groups `video`+`render`, SELinux
   `container_use_devices` on, `ttm.pages_limit=48236800`, linger,
   `ulimit -l unlimited`, `~/.config/hf/token`; run `just verify ivy`.
5. Pull the official Gufo image if not pre-pulled, `just sync ivy`, then smoke
   test `just serve ivy deepseek-v41` and the other models/pairs. Keep DS4 and
   old bundles until smoke tests pass; clean up old cockpit Gufo bundles later.
