# laptop — my interface into the homelab

Fedora Atomic (COSMIC). Not a server: it holds toolboxes for development and
the SSH/just tooling that drives everything else.

## Toolboxes

`toolbox/devel/Containerfile` builds the general dev image:

```sh
podman build -t homelab-devel hosts/laptop/toolbox/devel
toolbox create -i localhost/homelab-devel:latest homelab-devel
toolbox enter homelab-devel
```

Add more under `toolbox/<name>/` as needed (e.g. a ROCm-less `rust/` or
`k8s/` toolbox). Keep them small and derived from the same base.
