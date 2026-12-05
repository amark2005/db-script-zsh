#!/bin/sh
set -e

username="usrname"
pass="passname"
image="gvenzl/oracle-xe:21-slim"
container="oracle-xe"
volume="oracle-xe-data"
profile="oracle"

DOCKER="docker --context colima-${profile}"
started_colima=0

cleanup() {
  printf "\nShutting down Oracle XE...\n"
  $DOCKER stop "$container" >/dev/null 2>&1 || true
  if [ "$started_colima" -eq 1 ]; then
    printf "Stopping Colima profile '%s'...\n" "$profile"
    colima stop --profile "$profile" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT INT TERM

# 1. Verify Colima & Docker CLI exist
if ! command -v colima >/dev/null 2>&1 || ! command -v docker >/dev/null 2>&1; then
  printf "Error: 'colima' and 'docker' CLI are required (brew install colima docker).\n" >&2
  exit 1
fi

# 2. Start dedicated x86_64 + Rosetta Colima VM if not already running
if ! $DOCKER info >/dev/null 2>&1; then
  printf "Starting Colima '%s' VM (x86_64 + Rosetta)...\n" "$profile"
  colima start --profile "$profile" --arch x86_64 --vm-type=vz --vz-rosetta --cpu 4 --memory 4
  started_colima=1
fi

# 3. Pull x86_64 image if missing (auto-retry on network drops)
if ! $DOCKER image inspect "$image" >/dev/null 2>&1; then
  printf "Image not found locally. Downloading %s (linux/amd64)...\n" "$image"
  until $DOCKER pull --platform linux/amd64 "$image"; do
    printf "Network reset detected. Retrying download in 3 seconds...\n"
    sleep 3
  done
fi

# 4. Start existing container or initialize a new one
if [ -n "$($DOCKER ps -aq -f "name=^${container}$")" ]; then
  $DOCKER start "$container" >/dev/null
else
  $DOCKER run -d \
    --platform linux/amd64 \
    --name "$container" \
    -p 1521:1521 \
    -e ORACLE_PASSWORD="$pass" \
    -e APP_USER="$username" \
    -e APP_USER_PASSWORD="$pass" \
    -v "${volume}:/opt/oracle/oradata" \
    "$image" >/dev/null
fi

# 5. Wait for XEPDB1 to mount via SYSDBA first (prevents user-creation deadlock on fresh installs)
printf "Waiting for Oracle DB to mount...\n"
elapsed=0
until printf "WHENEVER SQLERROR EXIT FAILURE;\nALTER SESSION SET CONTAINER = XEPDB1;\nSELECT 1 FROM DUAL;\nEXIT;\n" | $DOCKER exec -i "$container" sqlplus -s -L / as sysdba >/dev/null 2>&1; do
  sleep 1
  elapsed=$((elapsed + 1))
  if [ "$elapsed" -ge 120 ]; then
    printf "Timed out waiting for Oracle XE. Last logs:\n" >&2
    $DOCKER logs --tail 25 "$container" >&2
    exit 1
  fi
done

# 6. Guarantee user exists in XEPDB1 (idempotent fallback)
printf "ALTER SESSION SET CONTAINER = XEPDB1;\nBEGIN EXECUTE IMMEDIATE 'CREATE USER %s IDENTIFIED BY %s'; EXECUTE IMMEDIATE 'GRANT CONNECT, RESOURCE, UNLIMITED TABLESPACE TO %s'; EXCEPTION WHEN OTHERS THEN IF SQLCODE != -1920 THEN RAISE; END IF; END;\n/\nEXIT;\n" \
  "$username" "$pass" "$username" | $DOCKER exec -i "$container" sqlplus -s / as sysdba >/dev/null

# 7. Wait for TNS listener to register XEPDB1 for user login
printf "Waiting for TNS listener...\n"
elapsed=0
until printf "WHENEVER SQLERROR EXIT FAILURE;\nSELECT 1 FROM DUAL;\nEXIT;\n" | $DOCKER exec -i "$container" sqlplus -s -L "${username}/${pass}@//localhost:1521/XEPDB1" >/dev/null 2>&1; do
  sleep 1
  elapsed=$((elapsed + 1))
  if [ "$elapsed" -ge 60 ]; then
    printf "Timed out waiting for TNS service XEPDB1.\n" >&2
    exit 1
  fi
done

# 8. Connect to SQL*Plus (uses rlwrap if installed via Homebrew)
if command -v rlwrap >/dev/null 2>&1; then
  rlwrap $DOCKER exec -it "$container" sqlplus "${username}/${pass}@//localhost:1521/XEPDB1"
else
  $DOCKER exec -it "$container" sqlplus "${username}/${pass}@//localhost:1521/XEPDB1"
fi
