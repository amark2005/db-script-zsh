#!/bin/sh
set -e

username="usrname"
pass="passname"
image="gvenzl/oracle-xe:21-slim"
container="oracle-xe"
volume="oracle-xe-data"

# 1. Determine privilege escalation (skip sudo if root or already in docker group)
if [ "$(id -u)" -eq 0 ] || id -nG | grep -qw "docker"; then
  SUDO=""
else
  SUDO="sudo"
  sudo -v
fi

DOCKER="$SUDO docker"
started_daemon=0

cleanup() {
  printf "\nShutting down Oracle XE...\n"
  $DOCKER stop "$container" >/dev/null 2>&1 || true
  if [ "$started_daemon" -eq 1 ] && command -v systemctl >/dev/null 2>&1; then
    printf "Stopping Docker daemon...\n"
    $SUDO systemctl stop docker.service docker.socket >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT INT TERM

# 2. Ensure Docker daemon is running (supports systemd and non-systemd distros)
if ! $DOCKER info >/dev/null 2>&1; then
  if command -v systemctl >/dev/null 2>&1; then
    $SUDO systemctl start docker.service
    started_daemon=1
  elif command -v service >/dev/null 2>&1; then
    $SUDO service docker start
    started_daemon=1
  else
    printf "Error: Docker daemon is not running and no supported service manager was found.\n" >&2
    exit 1
  fi
fi

# 3. Pull image if missing (auto-retry on network drops)
if ! $DOCKER image inspect "$image" >/dev/null 2>&1; then
  printf "Image not found locally. Downloading %s...\n" "$image"
  until $DOCKER pull "$image"; do
    printf "Network reset detected. Retrying download in 3 seconds...\n"
    sleep 3
  done
fi

# 4. Start existing container or initialize a new one
if [ -n "$($DOCKER ps -aq -f "name=^${container}$")" ]; then
  $DOCKER start "$container" >/dev/null
else
  $DOCKER run -d \
    --name "$container" \
    -p 1521:1521 \
    -e ORACLE_PASSWORD="$pass" \
    -e APP_USER="$username" \
    -e APP_USER_PASSWORD="$pass" \
    -v "${volume}:/opt/oracle/oradata" \
    "$image" >/dev/null
fi

# 5. Wait until XEPDB1 accepts connections and registers with the TNS listener
printf "Waiting for Oracle DB to be ready...\n"
elapsed=0
until printf "WHENEVER SQLERROR EXIT FAILURE;\nSELECT 1 FROM DUAL;\nEXIT;\n" | $DOCKER exec -i "$container" sqlplus -s -L "${username}/${pass}@//localhost:1521/XEPDB1" >/dev/null 2>&1; do
  sleep 1
  elapsed=$((elapsed + 1))
  if [ "$elapsed" -ge 90 ]; then
    printf "Timed out waiting for Oracle XE. Last logs:\n" >&2
    $DOCKER logs --tail 25 "$container" >&2
    exit 1
  fi
done

# 6. Guarantee user exists in XEPDB1 (idempotent fallback for fresh installs)
printf "ALTER SESSION SET CONTAINER = XEPDB1;\nBEGIN EXECUTE IMMEDIATE 'CREATE USER %s IDENTIFIED BY %s'; EXECUTE IMMEDIATE 'GRANT CONNECT, RESOURCE, UNLIMITED TABLESPACE TO %s'; EXCEPTION WHEN OTHERS THEN IF SQLCODE != -1920 THEN RAISE; END IF; END;\n/\nEXIT;\n" \
  "$username" "$pass" "$username" | $DOCKER exec -i "$container" sqlplus -s / as sysdba >/dev/null

# 7. Connect to SQL*Plus (uses rlwrap for arrow-key history if installed)
if command -v rlwrap >/dev/null 2>&1; then
  rlwrap $DOCKER exec -it "$container" sqlplus "${username}/${pass}@//localhost:1521/XEPDB1"
else
  $DOCKER exec -it "$container" sqlplus "${username}/${pass}@//localhost:1521/XEPDB1"
fi


