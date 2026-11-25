#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

project_dir=/opt/vaultwarden-ha
data_dir=/srv/vaultwarden-ha/data

exec 9>/run/lock/vaultwarden-backup.lock
flock -n 9 || exit 0

if ! mountpoint -q /srv/vaultwarden-ha; then
    echo "/srv/vaultwarden-ha is not mounted; refusing to back up." >&2
    exit 1
fi

cd "$project_dir"
if ! docker compose ps --status running --quiet vaultwarden | grep -q .; then
    echo "Vaultwarden is not running; refusing to create a backup." >&2
    exit 1
fi

snapshot=$(mktemp -d /srv/vaultwarden-ha/.snapshot.XXXXXX)
restart_needed=0
restart_vaultwarden() {
    docker compose start vaultwarden
}
cleanup() {
    status=$?
    trap - EXIT
    if (( restart_needed )); then
        if ! restart_vaultwarden; then
            echo "Failed to restart Vaultwarden after backup staging." >&2
            status=1
        fi
    fi
    if ! rm -rf -- "$snapshot"; then
        echo "Failed to remove backup staging directory: $snapshot" >&2
        status=1
    fi
    exit "$status"
}
trap cleanup EXIT

restart_needed=1
docker compose stop --timeout 30 vaultwarden
cp -a -- "$data_dir/." "$snapshot/"
restart_vaultwarden
restart_needed=0

(
    cd "$snapshot"
    borg create --stats --compression zstd,3 \
        "${BORG_REPO:?Set BORG_REPO in /etc/vaultwarden-ha/backup.env}::vaultwarden-{now:%Y-%m-%dT%H:%M:%S}" .
)
