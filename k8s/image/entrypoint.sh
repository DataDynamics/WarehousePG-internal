#!/bin/bash
# Pod entrypoint. Usage: entrypoint.sh coordinator|segment
#
# Both roles run sshd and PXF.
# segment:     Postgres is started over ssh by the coordinator.
# coordinator: initializes the cluster once, then starts and watches it.
set -uo pipefail
ROLE=${1:?role required}
source /etc/whpg-env.sh

: "${SERVICE_DOMAIN:?}" "${SEGMENT_HOSTS:?}" "${PRIMARIES_PER_HOST:?}"
INITIALIZED=/data/.whpg-initialized
MAINTENANCE=/data/.whpg-maintenance   # while this exists, the watchdog does nothing
PORT_BASE=6000
SEGMENTS=()
for ((i = 0; i < SEGMENT_HOSTS; i++)); do SEGMENTS+=("whpg-segment-$i.$SERVICE_DOMAIN"); done

log() { echo "$(date '+%F %T') [$ROLE] $*"; }
die() { log "ERROR: $*"; echo "$*" >/dev/termination-log 2>/dev/null; exit 1; }

# Interruptible, so that SIGTERM is handled at once.
pause() { sleep "$1" & wait $!; }

prepare() {
  # A second container on the same volume would corrupt it.
  exec 9>/data/.whpg-lock
  flock -n 9 || die "/data is in use by another container"
  mkdir -p /data/gpAdminLogs

  install -m 600 /secrets/ssh/id_ed25519 /secrets/ssh/host_ed25519 ~/.ssh/
  install -m 600 /secrets/ssh/id_ed25519.pub ~/.ssh/authorized_keys
  echo "* $(cut -d' ' -f1,2 /secrets/ssh/host_ed25519.pub)" >~/.ssh/known_hosts

  # No postgres can be running yet in a new container (see the lock above), but a
  # stale pid may match an unrelated process here and block startup.
  rm -f /data/coordinator/gpseg*/postmaster.pid /data/primary*/gpseg*/postmaster.pid

  /usr/sbin/sshd -f /etc/ssh/whpg_sshd_config -E /data/gpAdminLogs/sshd.log || die "sshd failed"
}

# PXF is optional for the database: report and retry, never exit.
watch_pxf() {
  [[ -d $PXF_BASE/conf ]] || pxf prepare || log "pxf prepare failed"
  while true; do
    pxf status >/dev/null 2>&1 || pxf start || log "pxf start failed, will retry"
    sleep 60
  done
}

# ---- segment ----------------------------------------------------------------
stop_segment() {
  trap '' TERM INT
  log "stopping: waiting for the coordinator to stop the segments"
  local n=0 pidfile pids=()
  while pgrep -x postgres >/dev/null && ((n++ < 45)); do sleep 1; done
  for pidfile in /data/primary*/gpseg*/postmaster.pid; do
    [[ -f $pidfile ]] || continue
    pg_ctl stop -D "${pidfile%/*}" -m fast -t 60 &
    pids+=($!)
  done
  ((${#pids[@]})) && wait "${pids[@]}"
  log "stopped"
  exit 0
}

run_segment() {
  for ((i = 1; i <= PRIMARIES_PER_HOST; i++)); do mkdir -p "/data/primary$i"; done
  trap stop_segment TERM INT
  log "ready for the coordinator"
  while true; do pause 60; done
}

# ---- coordinator ------------------------------------------------------------
wait_for_segments() {
  local host
  for host in "${SEGMENTS[@]}"; do
    until ssh -n -o BatchMode=yes "$host" true 2>/dev/null; do
      log "waiting for $host"
      pause 5
    done
  done
}

initialize() {
  local host dirs="" rc
  [[ -e $COORDINATOR_DATA_DIRECTORY ]] &&
    die "coordinator data exists without $INITIALIZED: earlier initialization failed, check /data/gpAdminLogs"
  for host in "${SEGMENTS[@]}"; do
    [[ -z $(ssh -n "$host" 'ls -d /data/primary*/gpseg* 2>/dev/null') ]] ||
      die "$host already has segment data but the coordinator has none: refusing to initialize"
  done

  for ((i = 1; i <= PRIMARIES_PER_HOST; i++)); do dirs+="/data/primary$i "; done
  mkdir -p /data/coordinator
  printf '%s\n' "${SEGMENTS[@]}" >/data/hostfile_segments
  cat >/data/gpinitsystem_config <<EOF
ARRAY_NAME="WarehousePG"
SEG_PREFIX=gpseg
PORT_BASE=$PORT_BASE
declare -a DATA_DIRECTORY=($dirs)
COORDINATOR_HOSTNAME=whpg-coordinator-0.$SERVICE_DOMAIN
COORDINATOR_DIRECTORY=/data/coordinator
COORDINATOR_PORT=$PGPORT
TRUSTED_SHELL=ssh
ENCODING=UNICODE
# Pod IPs change: pg_hba.conf must hold host names.
HBA_HOSTNAMES=1
EOF
  log "running gpinitsystem"
  # 0 = success, 1 = success with warnings; the checks below decide.
  gpinitsystem -a -c /data/gpinitsystem_config -h /data/hostfile_segments
  rc=$?
  ((rc <= 1)) || die "gpinitsystem failed ($rc)"
  configure || die "post-initialization configuration failed"
  touch "$INITIALIZED"
  log "cluster initialized"
}

# No set -e here: it has no effect in a function called with ||.
configure() {
  gpconfig -c shared_buffers -v "${SHARED_BUFFERS:?}" &&
  gpconfig -c gp_vmem_protect_limit -v "${SEGMENT_VMEM_MB:?}" -m "${COORDINATOR_VMEM_MB:?}" &&
  gpconfig -c password_encryption -v "'scram-sha-256'" || return 1
  cat >>"$COORDINATOR_DATA_DIRECTORY/pg_hba.conf" <<EOF || return 1
# Remote clients: password only, never as gpadmin
host  all  gpadmin  0.0.0.0/0       reject
host  all  all      ${CLIENT_CIDR:?}  scram-sha-256
EOF
  gpstop -a -r -M fast || return 1
  # log_statement: keep the password out of the server log.
  psql -XAtq -v ON_ERROR_STOP=1 -d postgres <<'EOF' || return 1
SET log_statement = 'none';
SET log_min_error_statement = 'panic';
\set user `echo "$WHPG_ADMIN_USER"`
\set password `echo "$WHPG_ADMIN_PASSWORD"`
CREATE ROLE :"user" LOGIN CREATEDB CREATEROLE PASSWORD :'password';
CREATE DATABASE warehouse OWNER :"user";
-- gpinitsystem sets a well-known default password
ALTER ROLE gpadmin PASSWORD NULL;
EOF
  psql -XAtq -v ON_ERROR_STOP=1 -d warehouse -c 'CREATE EXTENSION pxf' -c 'CREATE EXTENSION pxf_fdw'
}

# Prints the first instance that does not answer. "Rejecting" (starting up,
# recovering) counts as alive, and so does a busy server.
find_dead_instance() {
  local host p
  pg_isready -q -t 10; (($? < 2)) || { echo coordinator; return; }
  for host in "${SEGMENTS[@]}"; do
    for ((p = PORT_BASE; p < PORT_BASE + PRIMARIES_PER_HOST; p++)); do
      pg_isready -q -t 10 -h "$host" -p "$p"; (($? < 2)) || { echo "$host:$p"; return; }
    done
  done
}

restart_cluster() {
  wait_for_segments
  gpstop -a -M immediate
  pg_ctl status -D "$COORDINATOR_DATA_DIRECTORY" >/dev/null &&
    pg_ctl stop -D "$COORDINATOR_DATA_DIRECTORY" -m immediate
  gpstart -a
}

stop_coordinator() {
  trap '' TERM INT
  log "stopping the cluster"
  gpstop -a -M fast || pg_ctl stop -D "$COORDINATOR_DATA_DIRECTORY" -m fast
  exit 0
}

run_coordinator() {
  local dead failures=0
  trap 'exit 0' TERM INT
  wait_for_segments
  if [[ -f $INITIALIZED ]]; then
    trap stop_coordinator TERM INT
    log "starting the cluster"
    gpstart -a || log "gpstart failed, the watchdog will retry"
  else
    initialize
    trap stop_coordinator TERM INT
  fi
  while true; do
    pause 10
    [[ -e $MAINTENANCE ]] && { failures=0; continue; }
    dead=$(find_dead_instance)
    if [[ -z $dead ]]; then failures=0; continue; fi
    log "$dead does not answer ($((++failures))/3)"
    if ((failures >= 3)); then
      log "restarting the cluster"
      restart_cluster || log "restart failed, will retry"
      failures=0
    fi
  done
}

prepare
watch_pxf 9>&- &
case $ROLE in
  coordinator) run_coordinator ;;
  segment) run_segment ;;
  *) die "unknown role $ROLE" ;;
esac
