# Pull models from Hugging Face onto ivy's models drive.
#
# One-time setup on ivy (token never enters this repo):
#   mkdir -p ~/.config/hf && printf '%s\n' '<hf_token>' > ~/.config/hf/token
#
# Usage:
#   just fetch <org/repo> ds4                       # whole repo
#   just fetch <org/repo> ds4 <file.gguf>           # one file
#   just gufo-install ivy deepseek41-q2             # official Gufo bundle
#
# The model lands in /var/mnt/models/<dir>/, which quadlets mount read-only.
# Official Gufo bundles land under /var/mnt/models/gufo/<model-id>/.
#
# TODO(deferred): `just fetch` references docker.io/crazymax/hf-cli, which no
# longer exists on Docker Hub, so it cannot pull. There is no official HF CLI
# image; before relying on fetch, build a small pinned image or run the CLI via
# a pinned runner (e.g. `uvx huggingface_hub`). The token handling below is
# already safe for whatever image replaces it.
# Pull a Hugging Face repo/file into /var/mnt/models/<dir>/ on ivy.
[group('AI Models')]
fetch repo dir file="":
    #!/usr/bin/env bash
    set -euo pipefail
    ip=$(just ip ivy)
    ssh "core@${ip}" "bash -s -- '{{repo}}' '{{dir}}' '{{file}}'" <<'REMOTE'
    set -euo pipefail
    repo="$1"; dir="$2"; file="$3"
    mkdir -p "/var/mnt/models/$dir"
    args=(download "$repo")
    [ -n "$file" ] && args+=("$file")
    args+=(--local-dir "/var/mnt/models/$dir")
    token_args=()
    if [ -f "$HOME/.config/hf/token" ]; then
        # Keep the token out of argv: export it into the podman process
        # environment and pass --env HF_TOKEN with no inline value, so it
        # never appears in `ps` or /proc/<pid>/cmdline.
        export HF_TOKEN="$(cat "$HOME/.config/hf/token")"
        token_args=(-v "$HOME/.config/hf/token:/token:ro,z" --env HF_TOKEN)
    fi
    podman run --rm \
        -v /var/mnt/models:/models:z \
        "${token_args[@]}" \
        -w /models \
        docker.io/crazymax/hf-cli:latest "${args[@]}"
    REMOTE
    echo "fetched {{repo}} -> /var/mnt/models/{{dir}} on ivy"

# Install an official Gufo bundle into /var/mnt/models/gufo/<id>/ on ivy.
[group('AI Models')]
gufo-install host model_id:
    #!/usr/bin/env bash
    set -euo pipefail
    ip=$(just ip "{{host}}")
    reg="hosts/{{host}}/model-registry.json"
    img=$(python3 scripts/ivy_models.py --registry "$reg" runtime-image)
    ssh "core@${ip}" "bash -s -- '$img' '{{model_id}}'" <<'REMOTE'
    set -euo pipefail
    img="$1"; model_id="$2"
    mkdir -p /var/mnt/models/gufo
    token_args=()
    if [ -f "$HOME/.config/hf/token" ]; then
        # Keep the token out of argv: export it into the podman process
        # environment and pass --env HF_TOKEN with no inline value, so it
        # never appears in `ps` or /proc/<pid>/cmdline.
        export HF_TOKEN="$(cat "$HOME/.config/hf/token")"
        token_args=(-v "$HOME/.config/hf/token:/token:ro,z" --env HF_TOKEN)
    fi
    podman run --rm -it \
        --userns=keep-id:uid=1000,gid=1000 \
        -v /var/mnt/models/gufo:/models:rw,z \
        "${token_args[@]}" \
        -e GUFO_MODELS_DIR=/models \
        "$img" gufo model install "$model_id"
    REMOTE
    echo "installed Gufo {{model_id}} -> /var/mnt/models/gufo/{{model_id}} on {{host}}"
