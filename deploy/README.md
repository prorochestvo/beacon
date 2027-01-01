# Deployment

The release workflow builds and pushes `ghcr.io/prorochestvo/beacon:<tag>` from the
`Dockerfile`. It does not contact a host. The vault repository deploys the image through
`services/beacon/compose.yml`.

Beacon runs as a Docker container on vault. The container image includes `web`, `collector`,
`notifier`, and `migrator`; it does not include Chromium. The database path comes from
`BEACON_SQLITEDB_DSN` and points to the container data directory mounted by the vault
compose configuration. This repository does not define the mount path.

The collector and notifier run as systemd timers on vault through `docker exec`. The web
service runs in the container. Schema changes remain in `./migrations/*.sql`, and applied
migration filenames are immutable.

## Backups and inspection

The vault repository's `backup.sh` creates a SQLite snapshot with Python's `sqlite3` backup
API, checks the snapshot with `PRAGMA integrity_check`, and includes it in the vault Drive
archive.

Use `docker exec` on vault to run the container's `doctor` tooling. The `audit` command
checks configured rate sources; see [`cmd/doctor/README.md`](../cmd/doctor/README.md) for its
options and exit codes.
