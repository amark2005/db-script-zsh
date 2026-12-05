# db-script-zsh

POSIX shell wrappers that spin up local database engines on demand, idempotently provision a default user, drop into an interactive shell, and shut the database down on exit.

## Scripts

| Script | Platform | Runtime / Service | Client | Default Endpoint |
| :--- | :--- | :--- | :--- | :--- |
| `oracle.zsh` | Linux (`systemd` / `service`) | Docker (`gvenzl/oracle-xe:21-slim`) | `sqlplus` (`rlwrap` if available) | `localhost:1521/XEPDB1` |
| `oracle(macos).zsh` | macOS | Colima + Docker (`gvenzl/oracle-xe:21-slim`) | `sqlplus` | `localhost:1521/XEPDB1` |
| `mongodb.zsh` | Arch, Debian, macOS | Native (`mongodb` / `mongod` / `brew services`) | `mongosh` (`mongo` fallback) | `127.0.0.1:27017/amar` |

## Usage

```sh
chmod +x *.zsh

./oracle.zsh
./'oracle(macos).zsh'   # quote parentheses in zsh
./mongodb.zsh
