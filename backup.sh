#!/usr/bin/env bash
# mariadb_pull_backup.sh
# Online physical backup (mariadb-backup) of a dockerized MariaDB on a remote server,
# compressed into .tar.gz on the server's backup share, then pulled to this machine via rsync.
# Run it from cron on YOUR machine. Needs SSH key login (no password).
set -Eeuo pipefail
umask 077

##############################################################################
# Setting - please only edit this section
##############################################################################

# ---  SSH  ---
SERVER_HOST="srv"                 # IP OR hostname (or alias on ~/.ssh/config)
SERVER_PORT="22"
SERVER_USER="root"
SSH_KEY="/home/USR/.ssh/id_ed25519_backup"                        # مثلا /home/you/.ssh/id_ed25519 ؛ خالی = کلید پیش‌فرض

# --- Database On server
REMOTE_DB_CONTAINER="mariadb_sys_portal"
REMOTE_DB_USER="root"
REMOTE_DB_PASS='passwd'
REMOTE_DB_HOST="127.0.0.1"
REMOTE_DB_PORT="3306"

# ---- Directory path for saving backup on the server
REMOTE_BACKUP_HOST_DIR="/mnt/winshare/backfordev" # on server
REMOTE_BACKUP_CONTAINER_DIR="/backup"               # $REMOTE_BACKUP_HOST_DIR ON mounted in container
REMOTE_MOUNT_POINT="/mnt/winshare"

# ---- Path on your local system
LOCAL_BACKUP_DIR="/docker/mariadb-docker/backups"
LOCAL_KEEP=1  # count archive backupi

# others
BACKUP_PARALLEL=2  # sync thread on server
USE_INHIBIT=0  
LOG_FILE="${LOCAL_BACKUP_DIR}/backup.log"

##############################################################################
# please dont edit this is section
##############################################################################

mkdir -p "$LOCAL_BACKUP_DIR"
exec > >(tee -a "$LOG_FILE") 2>&1

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
die() { log "ERROR: $*"; exit 1; }
trap 'log "FAILED (line $LINENO, exit $?)"' ERR

for c in ssh rsync sha256sum flock; do
  command -v "$c" >/dev/null 2>&1 || die "Required command not found: $c"
done
[[ -n "$REMOTE_DB_PASS" && "$REMOTE_DB_PASS" != "CHANGE_ME" ]] || die "Set REMOTE_DB_PASS first"
[[ "$REMOTE_DB_USER$REMOTE_DB_PASS" != *$'\n'* ]] || die "Credentials must not contain newlines"

# Prevent overlapping runs on this machine
exec 8>"${LOCAL_BACKUP_DIR}/.lock"
flock -n 8 || die "Another backup is already running here"

SSH_ARGS=(-p "$SERVER_PORT" -o BatchMode=yes -o ConnectTimeout=15
          -o ServerAliveInterval=30 -o ServerAliveCountMax=40)
[[ -n "$SSH_KEY" ]] && SSH_ARGS+=(-i "$SSH_KEY" -o IdentitiesOnly=yes)
RSYNC_SSH="ssh"; for a in "${SSH_ARGS[@]}"; do RSYNC_SSH+=" $(printf '%q' "$a")"; done

NAME="mariadb_$(date '+%Y-%m-%d_%H-%M-%S')"
ARCHIVE="${NAME}.tar.gz"
[[ ! -e "${LOCAL_BACKUP_DIR}/${ARCHIVE}" ]] || die "Local archive already exists"

##############################################################################
# Remote part (runs on the server through ssh stdin)
##############################################################################
REMOTE_BODY=$(cat <<'REMOTE_EOF'
set -Eeuo pipefail
HOST_DIR_NAME="$HOST_DIR/$NAME"
CDIR="$CBASE/$NAME"
ARCHIVE_PATH="$HOST_DIR/$NAME.tar.gz"
CNF="/tmp/.mb_${NAME}.cnf"

exec 9>/tmp/mariadb_pull_backup.lock
flock -n 9 || { echo "Another backup is running on the server" >&2; exit 30; }

command -v docker >/dev/null 2>&1 || { echo "docker not found" >&2; exit 10; }
[[ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null)" == "true" ]] \
  || { echo "Container not running: $CONTAINER" >&2; exit 11; }
[[ -d "$HOST_DIR" ]] || { echo "Backup dir missing: $HOST_DIR" >&2; exit 12; }
mountpoint -q "$MOUNT_POINT" || { echo "$MOUNT_POINT is not mounted; refusing to write to system disk" >&2; exit 13; }
[[ ! -e "$HOST_DIR_NAME" && ! -e "$ARCHIVE_PATH" ]] || { echo "Destination already exists" >&2; exit 16; }

docker exec "$CONTAINER" sh -c 't="$1/.wtest.$$"; touch "$t" && rm -f "$t"' sh "$CBASE" </dev/null \
  || { echo "Container cannot write to $CBASE (check mount and permissions)" >&2; exit 17; }

BIN=$(docker exec "$CONTAINER" sh -c 'command -v mariadb-backup || command -v mariabackup' </dev/null) \
  || { echo "Neither mariadb-backup nor mariabackup found in container" >&2; exit 18; }
echo "Using binary: $BIN"

FINISHED=0
cleanup() {
  docker exec "$CONTAINER" rm -f "$CNF" </dev/null >/dev/null 2>&1 || true
  rm -f "$ARCHIVE_PATH.partial"
  # On failure, remove only the incomplete folder created by THIS run (never the finished archives)
  if [[ "$FINISHED" != "1" && "$CDIR" == "$CBASE"/mariadb_* ]]; then
    docker exec "$CONTAINER" rm -rf "$CDIR" </dev/null >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

esc() { local v=$1; v=${v//\\/\\\\}; v=${v//\"/\\\"}; printf '%s' "$v"; }
{
  printf '[client]\nuser="%s"\npassword="%s"\n' "$(esc "$DB_USER")" "$(esc "$DB_PASS")"
  [[ -n "$DB_HOST" ]] && printf 'host="%s"\nport=%s\n' "$DB_HOST" "$DB_PORT"
  true
} | docker exec -i "$CONTAINER" sh -c 'umask 077; cat > "$1"' sh "$CNF"

echo ">>> $(date '+%T') backup start"
docker exec "$CONTAINER" "$BIN" --defaults-extra-file="$CNF" --backup \
  --parallel="$PARALLEL" --target-dir="$CDIR" </dev/null
echo ">>> $(date '+%T') prepare start"
docker exec "$CONTAINER" "$BIN" --defaults-extra-file="$CNF" --prepare \
  --target-dir="$CDIR" </dev/null

[[ -s "$HOST_DIR_NAME/mariadb_backup_checkpoints" || -s "$HOST_DIR_NAME/xtrabackup_checkpoints" ]] \
  || { echo "Checkpoint file missing; backup invalid" >&2; exit 20; }

echo ">>> $(date '+%T') compressing"
LOWPRIO=(nice -n 19); command -v ionice >/dev/null 2>&1 && LOWPRIO+=(ionice -c3)
if command -v pigz >/dev/null 2>&1; then GZ=(pigz -3 -p 2); else GZ=(gzip -3); fi
"${LOWPRIO[@]}" tar -C "$HOST_DIR" -cf - "$NAME" | "${LOWPRIO[@]}" "${GZ[@]}" > "$ARCHIVE_PATH.partial"
gzip -t "$ARCHIVE_PATH.partial"
mv "$ARCHIVE_PATH.partial" "$ARCHIVE_PATH"
( cd "$HOST_DIR" && sha256sum "$NAME.tar.gz" > "$NAME.tar.gz.sha256" )

# Archive is verified: remove ONLY the uncompressed backup folder (archive + .sha256 are kept)
[[ -n "$NAME" && "$CDIR" == "$CBASE"/mariadb_* ]] || { echo "Unsafe path, not deleting" >&2; exit 40; }
docker exec "$CONTAINER" rm -rf "$CDIR" </dev/null
FINISHED=1

echo "REMOTE_ARCHIVE=$ARCHIVE_PATH"
echo ">>> $(date '+%T') remote done"
REMOTE_EOF
)

REMOTE_HEADER=$(printf 'NAME=%q\nCONTAINER=%q\nHOST_DIR=%q\nCBASE=%q\nMOUNT_POINT=%q\nDB_USER=%q\nDB_PASS=%q\nDB_HOST=%q\nDB_PORT=%q\nPARALLEL=%q\n' \
  "$NAME" "$REMOTE_DB_CONTAINER" "$REMOTE_BACKUP_HOST_DIR" "$REMOTE_BACKUP_CONTAINER_DIR" \
  "$REMOTE_MOUNT_POINT" "$REMOTE_DB_USER" "$REMOTE_DB_PASS" "$REMOTE_DB_HOST" "$REMOTE_DB_PORT" \
  "$BACKUP_PARALLEL")

log "Starting remote backup: $NAME (container: $REMOTE_DB_CONTAINER)"
ssh "${SSH_ARGS[@]}" "${SERVER_USER}@${SERVER_HOST}" 'bash -s' <<< "${REMOTE_HEADER}"$'\n'"${REMOTE_BODY}"

##############################################################################
# Pull to local + verify
##############################################################################
log "Pulling archive via rsync"
pull() {
  rsync -a --partial --human-readable --info=progress2 --timeout=600 -e "$RSYNC_SSH" \
    "${SERVER_USER}@${SERVER_HOST}:${REMOTE_BACKUP_HOST_DIR}/${ARCHIVE}" \
    "${SERVER_USER}@${SERVER_HOST}:${REMOTE_BACKUP_HOST_DIR}/${ARCHIVE}.sha256" \
    "${LOCAL_BACKUP_DIR}/"
}
INHIBIT=()
if [[ "$USE_INHIBIT" == "1" ]] && command -v systemd-inhibit >/dev/null 2>&1; then
  INHIBIT=(systemd-inhibit --what=sleep --who="MariaDB Backup" --why="Copying database backup")
fi
ok=0
for try in 1 2 3; do
  if ${INHIBIT[@]+"${INHIBIT[@]}"} bash -c "$(declare -f pull); $(declare -p SERVER_USER SERVER_HOST REMOTE_BACKUP_HOST_DIR ARCHIVE LOCAL_BACKUP_DIR RSYNC_SSH); pull"; then
    ok=1; break
  fi
  log "rsync attempt $try failed, retrying in 30s"; sleep 30
done
(( ok == 1 )) || die "rsync failed after 3 attempts (partial file kept; archive still on server)"

( cd "$LOCAL_BACKUP_DIR" && sha256sum -c "${ARCHIVE}.sha256" >/dev/null ) \
  || die "Checksum mismatch for ${ARCHIVE}"
gzip -t "${LOCAL_BACKUP_DIR}/${ARCHIVE}" || die "Local archive is corrupt"

# Local retention (server archives are never deleted)
if (( LOCAL_KEEP > 0 )); then
  mapfile -t old < <(cd "$LOCAL_BACKUP_DIR" && ls -1t mariadb_*.tar.gz 2>/dev/null | tail -n +"$((LOCAL_KEEP+1))")
  for f in "${old[@]}"; do
    [[ -n "$f" ]] || continue
    log "Removing old local backup: $f"
    rm -f -- "${LOCAL_BACKUP_DIR}/${f}" "${LOCAL_BACKUP_DIR}/${f}.sha256"
  done
fi

trap - ERR
log "SUCCESS: ${LOCAL_BACKUP_DIR}/${ARCHIVE} (verified). Server copy kept at ${REMOTE_BACKUP_HOST_DIR}/${ARCHIVE}"
