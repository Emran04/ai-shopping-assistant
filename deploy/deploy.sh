#!/usr/bin/env bash
set -euo pipefail
umask 077

mode=${1:-}
image=${2:-}
registry_user=${3:-}
image_pattern='^ghcr\.io/[a-z0-9][a-z0-9-]*/[a-z0-9][a-z0-9._-]*@sha256:[a-f0-9]{64}$'
user_pattern='^[A-Za-z0-9][A-Za-z0-9-]*(\[bot\])?$'

if ! [[ $image =~ $image_pattern ]] ||
   ! { [[ $mode == deploy && $# == 3 && $registry_user =~ $user_pattern ]] ||
       [[ $mode == rollback && $# == 2 ]]; }; then
    printf 'Usage: %s deploy IMAGE_DIGEST GHCR_USER < GHCR_TOKEN\n' "$0" >&2
    printf '       %s rollback LOCAL_IMAGE_DIGEST\n' "$0" >&2
    exit 2
fi

cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
export BACKEND_IMAGE="$image"
compose=(docker compose --env-file .env -f compose.yaml)

exec 9>.deploy.lock
flock -w 300 9

registry_config=
backup_file=
cleanup() {
    if [[ -n $registry_config ]]; then
        rm -rf -- "$registry_config"
    fi
    if [[ -n $backup_file ]]; then
        rm -f -- "$backup_file"
    fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

"${compose[@]}" config --quiet

pull_image() {
    local registry_token registry_auth
    if ! IFS= read -r registry_token || [[ -z $registry_token ]]; then
        printf 'Provide a GHCR token on standard input.\n' >&2
        return 1
    fi

    registry_config=$(mktemp -d)
    registry_auth=$(printf '%s:%s' "$registry_user" "$registry_token" | base64 | tr -d '\n')
    printf '{"auths":{"ghcr.io":{"auth":"%s"}}}\n' "$registry_auth" > "$registry_config/config.json"
    docker --config "$registry_config" pull "$image"
    rm -rf -- "$registry_config"
    registry_config=
}

backup_database() {
    local timestamp old_backups
    mkdir -p backups
    timestamp=$(date -u +%Y%m%dT%H%M%SZ)
    backup_file=$(mktemp backups/.pre-migrate.XXXXXXXX)
    "${compose[@]}" exec -T db sh -c 'PGPASSWORD="$POSTGRES_PASSWORD" pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" --format=custom' </dev/null > "$backup_file"
    mv -- "$backup_file" "backups/pre-migrate-${timestamp}.dump"
    backup_file=

    shopt -s nullglob
    old_backups=(backups/pre-migrate-*.dump)
    shopt -u nullglob
    if (( ${#old_backups[@]} > 10 )); then
        rm -f -- "${old_backups[@]:0:${#old_backups[@]}-10}"
    fi
}

if [[ $mode == deploy ]]; then
    pull_image
    "${compose[@]}" up -d --wait --wait-timeout 90 db </dev/null
    backup_database
    "${compose[@]}" run --rm --no-deps --pull never -T migrate </dev/null
else
    docker image inspect "$image" >/dev/null
    "${compose[@]}" up -d --wait --wait-timeout 90 db </dev/null
fi

if ! "${compose[@]}" up -d --no-deps --pull never --wait --wait-timeout 90 api </dev/null ||
   ! curl --fail --silent --show-error --max-time 10 http://127.0.0.1:8001/health/db >/dev/null; then
    printf 'API health check failed for %s. See deploy/README.md for logs and recovery.\n' "$image" >&2
    exit 1
fi

current_image=
previous_image=
if [[ -f releases ]]; then
    current_image=$(sed -n '1p' releases)
    previous_image=$(sed -n '2p' releases)
fi
if [[ $image != "$current_image" ]]; then
    previous_image=$current_image
fi
release_file=$(mktemp .releases.XXXXXXXX)
printf '%s\n%s\n' "$image" "$previous_image" > "$release_file"
mv -- "$release_file" releases
printf 'Healthy backend: %s\n' "$image"
