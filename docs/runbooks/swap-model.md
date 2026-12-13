# Runbook: swap the loaded model on ivy

Only one model runs at a time (the GPU/VRAM is the limit, not the disk).

```sh
just sync ivy          # if you changed any quadlet since last deploy
just serve ivy ds4     # stops ds4/ollama/gufo/loom, starts ds4
just logs ivy ds4      # follow startup; first load can take minutes
just unserve ivy       # unload everything
```

Check what's actually loaded:

```sh
ssh core@<ivy-ip> 'systemctl --user list-units --plain --no-legend | grep -E "ds4|ollama|gufo|loom"'
```

Notes:

- `just serve` is a plain `systemctl --user stop …; systemctl --user start …`;
  it does not wait for a clean unload beyond what systemd does. If a model is
  slow to die, `ssh … 'systemctl --user stop ds4.service'` and check
  `podman ps`.
- After rebooting ivy nothing is loaded. Run `just serve ivy <model>`.
- The serving endpoint binds to the LAN address rendered by `just sync` from
  `secrets/inventory.toml` (`hosts.ivy.ip`), e.g. `http://<ivy-ip>:8000`.
