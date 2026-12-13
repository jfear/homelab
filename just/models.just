# Pull models from Hugging Face onto ivy's models drive.
#
# One-time setup on ivy (token never enters this repo):
#   mkdir -p ~/.config/hf && printf '%s\n' '<hf_token>' > ~/.config/hf/token
#
# Usage:
#   just fetch <org/repo> ds4                       # whole repo
#   just fetch <org/repo> ds4 <file.gguf>           # one file
#
# The model lands in /var/mnt/models/<dir>/, which quadlets mount read-only.
fetch repo dir file="":
    #!/usr/bin/env bash
    set -euo pipefail
    source inventory/hosts.sh
    ip=$(host_ip ivy)
    ssh "core@${ip}" "bash -s -- '{{repo}}' '{{dir}}' '{{file}}'" <<'REMOTE'
    set -euo pipefail
    repo="$1"; dir="$2"; file="$3"
    mkdir -p "/var/mnt/models/$dir"
    args=(download "$repo")
    [ -n "$file" ] && args+=("$file")
    args+=(--local-dir "/var/mnt/models/$dir")
    podman run --rm \
        -v /var/mnt/models:/models:z \
        -v "$HOME/.config/hf/token:/token:ro,z" \
        -e HF_TOKEN="$(cat /token)" \
        -w /models \
        docker.io/crazymax/hf-cli:latest "${args[@]}"
    REMOTE
    echo "fetched {{repo}} -> /var/mnt/models/{{dir}} on ivy"
