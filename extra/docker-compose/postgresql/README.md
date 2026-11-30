# Fredbet with PostgreSQL database

This is a simple example using FredBet with PostgreSQL database.

## Startup

    docker compose up -d

## Access

FredBet is published on a random host port. Look it up with

    docker compose port fredbet 8080

and login to FredBet on the printed address, e.g. http://localhost:32768.

You can login to Databasus for backup configuration on http://localhost:4005.

You can login to CloudBeaver to browse and query the database on http://localhost:8978.

You can login to the MinIO console on http://localhost:9001 (`minioadmin` / `minioadmin`) to see the backup files.

## Automatic S3 backup with MinIO

On `docker compose up -d` the one-shot container `databasus-init` creates the bucket `fredbet-backups` in MinIO
and then runs `databasus-setup.sh` (see below) to create a daily S3 backup job in Databasus. The settings are
the environment variables of `databasus-init` in `docker-compose.yml`. Its output shows what was done:

    docker compose logs databasus-init

The container exits after the setup. Run it again with `docker compose up databasus-init`.
If you already created a Databasus admin user in the UI, set `DATABASUS_ADMIN_EMAIL` and `DATABASUS_ADMIN_PASSWORD`
of `databasus-init` to that user. If the database already backs up to another storage, the init container stops
with an error, because switching deletes the existing backups (see below); set `CONFIRM_STORAGE_SWITCH: "true"` to switch.

## Backup setup with Databasus

The script `databasus-setup.sh` configures a daily backup job for the `fredbetdb` database in Databasus via its REST API,
so no manual setup in the web UI is needed. It requires `curl` and `jq` and the running stack (`docker compose up -d`).

    ./databasus-setup.sh

The script

* creates the Databasus admin user on the first run (`admin@fredbet.local` / `Admin4Admin!`) or signs in with it,
* creates the workspace `fredbet`, the storage and the database connection,
* tests the storage connection before saving it,
* configures the backup job: daily at 02:00 UTC, backups are kept for one week.

It can be run again at any time: existing workspace, storage and database are reused and the backup job is updated.

### Storage location

The backups can be stored locally (in the `databasus-vol` volume of the Databasus container) or in an S3 bucket
(AWS S3 or an S3 compatible service like MinIO). The script asks for the storage type and the S3 settings
that are needed. Every value can also be given as environment variable, e.g. to run the script without prompts:

    STORAGE_TYPE=local ./databasus-setup.sh

    STORAGE_TYPE=s3 \
    S3_BUCKET=fredbet-backups \
    S3_ACCESS_KEY=... \
    S3_SECRET_KEY=... \
    S3_ENDPOINT=http://minio:9000 \
    ./databasus-setup.sh

| Variable             | Description                                                   | Default                     |
|----------------------|---------------------------------------------------------------|-----------------------------|
| `STORAGE_TYPE`       | `local` or `s3`                                               | asked, `local`              |
| `S3_BUCKET`          | Bucket name                                                   | required for S3             |
| `S3_ACCESS_KEY`      | Access key ID                                                 | required for S3             |
| `S3_SECRET_KEY`      | Secret access key                                             | required for S3             |
| `S3_ENDPOINT`        | Endpoint of an S3 compatible service, empty for AWS           | empty                       |
| `S3_REGION`          | Region of the bucket, empty to look it up                     | empty                       |
| `S3_PREFIX`          | Prefix of every stored object                                 | empty                       |
| `S3_VIRTUAL_HOSTED`  | Virtual-hosted style addressing (`true`/`false`)              | `true` for AWS, else `false` |
| `S3_SKIP_TLS_VERIFY` | Skip the TLS certificate verification (`true`/`false`)        | `false`                     |
| `S3_STORAGE_CLASS`   | Storage class, empty for the bucket's default                 | empty                       |

An existing storage is reused unchanged. To change its settings, edit or delete it in the Databasus UI first.

**Attention:** Switching the backup job to another storage deletes all existing backups of the database in Databasus.
The script asks for confirmation before; without a terminal `CONFIRM_STORAGE_SWITCH=true` is required.

### Further options

| Variable                   | Description                                                                      | Default                 |
|----------------------------|----------------------------------------------------------------------------------|-------------------------|
| `DATABASUS_URL`            | URL of Databasus                                                                 | `http://localhost:4005` |
| `DATABASUS_ADMIN_EMAIL`    | Admin user (use your own if you already signed up in the UI)                     | `admin@fredbet.local`   |
| `DATABASUS_ADMIN_PASSWORD` | Password of the admin user                                                       | `Admin4Admin!`          |
| `BACKUP_TIME_UTC`          | Time of the daily backup (`HH:MM`, UTC)                                          | `02:00`                 |
| `RETENTION_PERIOD`         | How long backups are kept: `DAY`, `WEEK`, `MONTH`, `THREE_MONTHS`, `YEAR`, `FOREVER`, ... | `WEEK`        |
| `RUN_BACKUP_NOW`           | `true` starts a backup right after the setup                                     | `false`                 |
| `CONFIRM_STORAGE_SWITCH`   | `true` confirms switching to another storage without asking                      | not set                 |

Sign-in with a second factor (2FA) is not supported by the script.
