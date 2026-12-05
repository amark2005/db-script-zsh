#!/bin/sh
set -e

username="amar"
pass="amark2005"
db_name="amardb"
host="127.0.0.1"
port="27017"

OS="$(uname -s)"
SUDO=""
SERVICE_MGR=""
MONGO_SVC=""
LOG_FILE=""

# 1. Detect OS, service manager, unit name, and privilege escalation
case "$OS" in
  Darwin)
    if [ "$(id -u)" -eq 0 ]; then
      printf "Error: Run this script as your normal macOS user, not root.\n" >&2
      exit 1
    fi
    if ! command -v brew >/dev/null 2>&1; then
      printf "Error: Homebrew is required to manage MongoDB on macOS.\n" >&2
      exit 1
    fi
    SERVICE_MGR="brew"
    MONGO_SVC="$(brew services list | awk '/^mongodb-community/ {print $1; exit}')"
    if [ -z "$MONGO_SVC" ]; then
      MONGO_SVC="$(brew list --formula 2>/dev/null | grep -E '^mongodb-community' | head -n 1 || true)"
    fi
    if [ -z "$MONGO_SVC" ]; then
      printf "Error: No mongodb-community formula found in Homebrew.\n" >&2
      exit 1
    fi
    LOG_FILE="$(brew --prefix)/var/log/mongodb/mongo.log"
    ;;
  Linux)
    if [ "$(id -u)" -ne 0 ]; then
      SUDO="sudo"
      sudo -v
    fi
    LOG_FILE="/var/log/mongodb/mongod.log"

    if command -v systemctl >/dev/null 2>&1; then
      SERVICE_MGR="systemctl"
      if systemctl list-unit-files --type=service 2>/dev/null | grep -q '^mongodb\.service'; then
        MONGO_SVC="mongodb"
      elif systemctl list-unit-files --type=service 2>/dev/null | grep -q '^mongod\.service'; then
        MONGO_SVC="mongod"
      else
        printf "Error: Neither mongodb.service nor mongod.service was found.\n" >&2
        exit 1
      fi
    elif command -v service >/dev/null 2>&1; then
      SERVICE_MGR="service"
      if [ -f /etc/init.d/mongod ]; then
        MONGO_SVC="mongod"
      elif [ -f /etc/init.d/mongodb ]; then
        MONGO_SVC="mongodb"
      else
        printf "Error: No MongoDB init script found in /etc/init.d/.\n" >&2
        exit 1
      fi
    else
      printf "Error: No supported service manager (systemctl or service) found.\n" >&2
      exit 1
    fi
    ;;
  *)
    printf "Error: Unsupported OS: %s\n" "$OS" >&2
    exit 1
    ;;
esac

# 2. Enable a single-node replica set before starting MongoDB
configure_replica_set() {
  CONFIG_FILE=""
  case "$OS" in
    Linux)
      if [ -f /etc/mongod.conf ]; then
        CONFIG_FILE="/etc/mongod.conf"
      elif [ -f /etc/mongodb.conf ]; then
        CONFIG_FILE="/etc/mongodb.conf"
      else
        printf "Error: MongoDB config file not found (/etc/mongod.conf or /etc/mongodb.conf).\n" >&2
        exit 1
      fi
      ;;
    Darwin)
      CONFIG_FILE="$(brew --prefix)/etc/mongod.conf"
      if [ ! -f "$CONFIG_FILE" ]; then
        printf "Error: MongoDB config file not found: %s\n" "$CONFIG_FILE" >&2
        exit 1
      fi
      ;;
  esac

  # Update or add replication.replSetName without requiring yq.
  if ! $SUDO python3 - "$CONFIG_FILE" <<'PYCONFIG'
import pathlib, re, sys
path = pathlib.Path(sys.argv[1])
text = path.read_text()
lines = text.splitlines()
start = next((i for i, line in enumerate(lines) if re.match(r'^replication\s*:', line)), None)
changed = False
if start is None:
    if text and not text.endswith('\n'):
        lines.append('')
    lines += ['replication:', '  replSetName: rs0']
    changed = True
else:
    end = next((i for i in range(start + 1, len(lines))
                if lines[i].strip() and not lines[i][0].isspace() and not lines[i].lstrip().startswith('#')),
               len(lines))
    key = next((i for i in range(start + 1, end)
                if re.match(r'^\s+replSetName\s*:', lines[i])), None)
    if key is None:
        lines.insert(end, '  replSetName: rs0')
        changed = True
    elif re.sub(r'\s+#.*$', '', lines[key]).split(':', 1)[1].strip() != 'rs0':
        indent = re.match(r'^\s*', lines[key]).group(0)
        lines[key] = indent + 'replSetName: rs0'
        changed = True
if changed:
    path.write_text('\n'.join(lines) + '\n')
PYCONFIG
  then
    printf "Error: Could not update MongoDB config.\n" >&2
    exit 1
  fi

  if [ "${changed:-0}" = "1" ]; then :; fi
  printf "Replica-set configuration ensured in %s\n" "$CONFIG_FILE"

  # Restart so mongod loads the replica-set setting, even if it was already running.
  case "$SERVICE_MGR" in
    brew)
      brew services restart "$MONGO_SVC" >/dev/null
      ;;
    systemctl)
      $SUDO systemctl restart "$MONGO_SVC"
      ;;
    service)
      $SUDO service "$MONGO_SVC" restart
      ;;
  esac
}

configure_replica_set

# 3. Always stop MongoDB when exiting the shell
cleanup() {
  printf "\nShutting down MongoDB (%s)...\n" "$MONGO_SVC"
  case "$SERVICE_MGR" in
    brew)
      brew services stop "$MONGO_SVC" >/dev/null 2>&1 || true
      ;;
    systemctl)
      $SUDO systemctl stop "$MONGO_SVC" >/dev/null 2>&1 || true
      ;;
    service)
      $SUDO service "$MONGO_SVC" stop >/dev/null 2>&1 || true
      ;;
  esac
}
trap cleanup EXIT INT TERM

# 4. Locate MongoDB shell (mongosh preferred, legacy mongo fallback)
if command -v mongosh >/dev/null 2>&1; then
  SHELL_BIN="mongosh"
elif command -v mongo >/dev/null 2>&1; then
  SHELL_BIN="mongo"
else
  printf "Error: Neither 'mongosh' nor 'mongo' was found in PATH.\n" >&2
  exit 1
fi

# 5. Start MongoDB daemon if not already running
if ! pgrep -x mongod >/dev/null 2>&1; then
  printf "Starting MongoDB (%s)...\n" "$MONGO_SVC"
  case "$SERVICE_MGR" in
    brew)
      brew services start "$MONGO_SVC" >/dev/null
      ;;
    systemctl)
      $SUDO systemctl start "$MONGO_SVC"
      ;;
    service)
      $SUDO service "$MONGO_SVC" start
      ;;
  esac
fi

# 6. Wait until mongod accepts connections
printf "Waiting for MongoDB to be ready...\n"
elapsed=0
until "$SHELL_BIN" --quiet --host "$host" --port "$port" --eval "db.runCommand({ hello: 1 }).ok" >/dev/null 2>&1; do
  sleep 1
  elapsed=$((elapsed + 1))
  if [ "$elapsed" -ge 60 ]; then
    printf "Timed out waiting for MongoDB.\n" >&2
    if [ -r "$LOG_FILE" ]; then
      printf "Last 25 lines of %s:\n" "$LOG_FILE" >&2
      tail -n 25 "$LOG_FILE" >&2
    fi
    exit 1
  fi
done

# 7. Idempotently ensure user exists in 'admin' and detect whether auth is enforced
auth_required=0
if "$SHELL_BIN" --quiet --host "$host" --port "$port" \
  -u "$username" -p "$pass" --authenticationDatabase admin \
  --eval "db.runCommand({ ping: 1 }).ok" >/dev/null 2>&1; then
  auth_required=1
else
  "$SHELL_BIN" --quiet --host "$host" --port "$port" admin --eval "
    if (!db.getUser('${username}')) {
      db.createUser({
        user: '${username}',
        pwd: '${pass}',
        roles: [
          { role: 'readWriteAnyDatabase', db: 'admin' },
          { role: 'dbAdminAnyDatabase', db: 'admin' },
          { role: 'userAdminAnyDatabase', db: 'admin' }
        ]
      });
    }
  " >/dev/null 2>&1 || true

  if "$SHELL_BIN" --quiet --host "$host" --port "$port" \
    -u "$username" -p "$pass" --authenticationDatabase admin \
    --eval "db.runCommand({ ping: 1 }).ok" >/dev/null 2>&1; then
    auth_required=1
  fi
fi

# 8. Connect to interactive shell (no exec, so EXIT trap runs cleanup on exit)
if [ "$auth_required" -eq 1 ]; then
  "$SHELL_BIN" --host "$host" --port "$port" \
    -u "$username" -p "$pass" --authenticationDatabase admin "$db_name"
else
  "$SHELL_BIN" --host "$host" --port "$port" "$db_name"
fi
