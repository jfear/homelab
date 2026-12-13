# Runbook: add a model to ivy

## 1. Get the weights onto the models drive

```sh
just fetch <org/repo> <dir>                 # whole repo -> /var/mnt/models/<dir>
just fetch <org/repo> <dir> <file.gguf>     # one file
```

`just fetch` runs the HF CLI in a container on ivy. It needs a token at
`~/.config/hf/token` on ivy (never in this repo). Without the token, public
repos still work.

Manual equivalent (what we did first, fine for a one-off):

```sh
ssh core@<ivy-ip>
huggingface-cli download <org/repo> --local-dir /var/mnt/models/<dir>
```

## 2. Create the quadlet

Copy `hosts/ivy/quadlets/containers/ds4.container.j2` to `<dir>.container.j2` and change:

- `Image=` → the Strix Halo toolbox image for this runtime (pin by digest if
  possible).
- `Volume=/var/mnt/models/<dir>:/models:ro` and the KV cache path.
- `Exec=` → the server command for this model.
- `PublishPort={{ hosts[host].ip }}:<port>:<port>` — keep the template form;
  `just sync` renders the real address.
- Leave out `[Install]`: the model must not auto-start.

## 3. Deploy and serve

```sh
just sync ivy
just serve ivy <dir>
just logs ivy <dir>
```

## 4. If a second model must be loadable concurrently

Don't stack containers on the GPU. Either:
- switch models as above, or
- add the new unit name to the stop list in `just/services.just` (`serve` and
  `unserve`) so switching stays correct.
