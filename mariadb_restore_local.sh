#!/usr/bin/env bash
# mariadb_restore_local.sh
# Restores the newest (or a given) backup made by mariadb_pull_backup.sh into the LOCAL
# dockerized MariaDB. The local datadir is REPLACED by the production copy.
# Usage:  ./mariadb_restore_local.sh                 -> latest backup in LOCAL_BACKUP_DIR
#         ./mariadb_restore_local.sh /path/x.tar.gz  -> a specific backup
set -Eeuo pipefail
umask 077

##############################################################################
# only edit this is section
##############################################################################

LOCAL_DB_CONTAINER="mariadb"                  # container on your local system
LOCAL_BACKUP_DIR="/docker/mariadb-docker/backups"   # Path for this script file 
WORK_DIR="/docker/mariadb-docker/restore_tmp"       # temp directory for extract archive
DATADIR_IN_CONTAINER="/var/lib/mysql"               # data path mariadb on container
KEEP_PREV=1

LOCAL_DB_USER="root" # local mariadb user
LOCAL_DB_PASS="passwd" # local mariadb password

##############################################################################
# please dont edit this is section
##############################################################################

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
die() { log "ERROR: $*"; exit 1; }

for c in docker tar sha256sum flock; do
  command -v "$c" >/dev/null 2>&1 || die "Required command not found: $c"
done

mkdir -p "$WORK_DIR"
exec 8>"${WORK_DIR}/.lock"
flock -n 8 || die "Another restore is already running"

docker inspect "$LOCAL_DB_CONTAINER" >/dev/null 2>&1 || die "Container not found: $LOCAL_DB_CONTAINER"

# ---- pick backup file ----
BACKUP_FILE="${1:-}"
if [[ -z "$BACKUP_FILE" ]]; then
  BACKUP_FILE=$(ls -1t "$LOCAL_BACKUP_DIR"/mariadb_*.tar.gz 2>/dev/null | head -n1 || true)
fi
[[ -n "$BACKUP_FILE" && -f "$BACKUP_FILE" ]] || die "No backup archive found in $LOCAL_BACKUP_DIR"
log "Using backup: $BACKUP_FILE"

if [[ -f "${BACKUP_FILE}.sha256" ]]; then
  ( cd "$(dirname "$BACKUP_FILE")" && sha256sum -c "$(basename "$BACKUP_FILE").sha256" >/dev/null ) \
    || die "Checksum mismatch for $BACKUP_FILE"
  log "Checksum OK"
else
  gzip -t "$BACKUP_FILE" || die "Archive is corrupt"
fi

# ---- find datadir (host path) and image of the local container ----
DATADIR=$(docker inspect -f "{{range .Mounts}}{{if eq .Destination \"${DATADIR_IN_CONTAINER}\"}}{{.Source}}{{end}}{{end}}" "$LOCAL_DB_CONTAINER")
IMAGE=$(docker inspect -f '{{.Config.Image}}' "$LOCAL_DB_CONTAINER")
[[ -n "$DATADIR" && -d "$DATADIR" ]] || die "Could not find host path mounted at ${DATADIR_IN_CONTAINER} in $LOCAL_DB_CONTAINER"
[[ "$DATADIR" != "/" && "$DATADIR" != "/var/lib" && ${#DATADIR} -gt 5 ]] || die "Unsafe datadir: $DATADIR"
log "Local datadir: $DATADIR  | image: $IMAGE"

# ---- extract ----
BASENAME=$(basename "$BACKUP_FILE" .tar.gz)
EXTRACT="${WORK_DIR}/${BASENAME}"
rm -rf "$EXTRACT"
mkdir -p "$WORK_DIR"
log "Extracting to $WORK_DIR (this may take a while)"
tar -C "$WORK_DIR" -xzf "$BACKUP_FILE"
[[ -d "$EXTRACT" ]] || die "Expected folder not found after extract: $EXTRACT"
if [[ -f "$EXTRACT/mariadb_backup_info" ]]; then grep -E 'server_version|tool_version' "$EXTRACT/mariadb_backup_info" || true; fi
if [[ -f "$EXTRACT/xtrabackup_info" ]]; then grep -E 'server_version|tool_version' "$EXTRACT/xtrabackup_info" || true; fi

# ---- rollback support ----
PREV="${DATADIR}.prev"
SWAPPED=0; DONE=0
rollback() {
  if (( DONE == 0 )); then
    log "Restore failed - rolling back local datadir"
    docker stop "$LOCAL_DB_CONTAINER" >/dev/null 2>&1 || true
    if (( SWAPPED == 1 )) && [[ -d "$PREV" ]]; then
      rm -rf "$DATADIR"
      mv "$PREV" "$DATADIR"
    fi
    docker start "$LOCAL_DB_CONTAINER" >/dev/null 2>&1 || true
  fi
  rm -rf "$EXTRACT"
}
trap rollback EXIT

# ---- swap datadir ----
log "Stopping $LOCAL_DB_CONTAINER"
docker stop -t 120 "$LOCAL_DB_CONTAINER" >/dev/null

rm -rf "$PREV"
mv "$DATADIR" "$PREV"
mkdir -p "$DATADIR"
SWAPPED=1

# ---- copy-back using the same image (same MariaDB version) ----
log "Running copy-back"
docker run --rm --user root --entrypoint sh \
  -v "${DATADIR}:${DATADIR_IN_CONTAINER}" -v "${EXTRACT}:/restore:ro" \
  "$IMAGE" -c '
    BIN=$(command -v mariadb-backup || command -v mariabackup) || { echo "no mariadb-backup in image" >&2; exit 1; }
    "$BIN" --copy-back --datadir='"$DATADIR_IN_CONTAINER"' --target-dir=/restore &&
    chown -R mysql:mysql '"$DATADIR_IN_CONTAINER"'
  '

# ---- start & wait ----
log "Starting $LOCAL_DB_CONTAINER"
docker start "$LOCAL_DB_CONTAINER" >/dev/null
ok=0
for i in $(seq 1 90); do
  if [[ "$(docker inspect -f '{{.State.Running}}' "$LOCAL_DB_CONTAINER")" != "true" ]]; then break; fi
  if docker exec "$LOCAL_DB_CONTAINER" sh -c 'mariadb-admin ping --silent 2>/dev/null || mysqladmin ping --silent 2>/dev/null' >/dev/null 2>&1; then ok=1; break; fi
  sleep 2
done
if (( ok == 0 )); then
  docker logs --tail 30 "$LOCAL_DB_CONTAINER" 2>&1 || true
  die "MariaDB did not come up after restore"
fi

if [[ -n "$LOCAL_DB_PASS" ]]; then
  n=$(docker exec -e MYSQL_PWD="$LOCAL_DB_PASS" "$LOCAL_DB_CONTAINER" sh -c \
      "(mariadb || mysql) -u'${LOCAL_DB_USER}' -N -e 'SELECT COUNT(*) FROM information_schema.tables'" 2>&1) \
    || { log "WARNING: login test failed: $n"; n=""; }
  [[ -z "$n" ]] || log "Sanity check OK: $n tables visible"
fi

DONE=1
(( KEEP_PREV == 1 )) || rm -rf "$PREV"
log "SUCCESS: local MariaDB now contains: $BASENAME"
log "Login with the PRODUCTION user/password (they came with the data)."
