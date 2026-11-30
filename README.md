# db-backup

Stream MySQL, MariaDB and PostgreSQL backups straight to object storage with
[rclone](https://rclone.org), with no temporary files:

```
dump | gzip -c | rclone rcat <remote>/<timestamp>/<database>.sql.gz
```

It uses the same dump flags as Laravel Forge's own backups, adds flat or
tiered (hourly/daily/monthly) retention and an optional secondary copy, and
can ping a URL with the outcome of every run.

## Install

On the server (Ubuntu, Debian or RHEL-family Linux, amd64 or arm64):

```bash
curl -fsSL https://raw.githubusercontent.com/webhappens/db-backup/main/install.sh | sudo bash
```

This installs the latest release to `/usr/local/bin/db-backup`. If rclone is
missing or too old, it also installs a current rclone from rclone.org (as a
`.deb` or `.rpm` where the system uses one), checked against rclone's
published checksums. Install a specific release with
`sudo bash -s -- --version v1.0.0`.

### Upgrading

Run the same command again. It upgrades to the latest release with the
installed major version, so a server on 1.x only moves to newer 1.x releases.
A new major version can need changes to existing jobs, so the installer only
reports it; read its release notes, then install it with `--version`.

That makes upgrades safe to schedule, e.g. as a weekly Forge scheduled job
run as root:

```bash
curl -fsSL https://raw.githubusercontent.com/webhappens/db-backup/main/install.sh | bash
```

A scheduled upgrade runs whatever is on `main` as root on every server that
has it, so keep `main` protected (changes through pull requests, no force
pushes).

## Set up

Do every step as the user that will run the backups (e.g. `forge`), not
root: rclone and MySQL keep their credentials in that user's home directory,
and a job run as `forge` won't find ones set up as root.

### 1. Add an rclone remote

Run `rclone config` and add a remote for the bucket. Any rclone backend
works; this walks through Cloudflare R2.

In the Cloudflare dashboard, create an R2 API token with **Object Read &
Write** on the bucket, and note its access key ID, secret access key and your
account ID. Then in `rclone config`, add a remote named `r2` of type
`s3` (Amazon S3 compliant) with provider `Cloudflare`, the keys, and the
endpoint `https://<account-id>.r2.cloudflarestorage.com`. It's saved to
`~/.config/rclone/rclone.conf` like this:

```ini
[r2]
type = s3
provider = Cloudflare
access_key_id = <access key id>
secret_access_key = <secret access key>
region = auto
endpoint = https://<account-id>.r2.cloudflarestorage.com
no_check_bucket = true
```

Add `no_check_bucket = true` by hand (or under the advanced options): a
token limited to one bucket can't check or create buckets, so uploads fail
without it.

Check the remote can see the bucket (no output and no error is fine for an
empty bucket):

```bash
rclone lsf r2:my-bucket
```

Backups go to `<remote>:<bucket>/<path>`, e.g. `--primary r2:my-bucket/database`.

### 2. Store the database credentials

**MySQL: a login path (recommended).** `mysql_config_editor` stores the
credentials in `~/.mylogin.cnf`, readable only by that user, so the password
isn't in an env file or the job's command line. It asks for the password:

```bash
mysql_config_editor set --login-path=backup --host=127.0.0.1 --user=forge --password
mysql --login-path=backup -e 'SHOW DATABASES'   # check it
```

Then pass `--login-path backup` (or `DB_LOGIN_PATH=backup` in an env file).
The user needs to be able to read every database it backs up; on Forge,
the `forge` database user can.

**PostgreSQL:** use a `~/.pg_service.conf` service with `--service`, or peer
authentication over the socket; `db-backup --help` has both.

**Otherwise (e.g. MariaDB, which doesn't include `mysql_config_editor`):**
put the password in an env file only that user can read
(`chmod 600 ~/db-backup.env`) and pass `--env ~/db-backup.env`:

```bash
DB_DRIVER=mariadb          # mysql | mariadb | pgsql
DB_USER=forge
DB_PASSWORD=secret
```

### 3. Try a dry run

```bash
db-backup --login-path backup --primary r2:my-bucket/database --dry-run
```

It connects to the database to list what it would back up, but uploads and
deletes nothing. Then run it once without `--dry-run`, and check the bucket
with `rclone lsf -R r2:my-bucket/database`.

### 4. Schedule it

As a Forge scheduled job, run as `forge`, hourly:

```bash
/usr/local/bin/db-backup --login-path backup --primary r2:my-bucket/database --log /home/forge/db-backup.log --hourly 24 --daily 30 --monthly 12 --ping-success https://<heartbeat-url>
```

Or in `/etc/cron.d/db-backup`:

```
0 * * * * forge /usr/local/bin/db-backup --login-path backup --primary r2:my-bucket/database --log /home/forge/db-backup.log --hourly 24 --daily 30 --monthly 12
```

Tiered retention (`--hourly`, `--daily`, `--monthly`) only needs one hourly
job: each run thins older backups down to one a day, then one a month.

Every option can go on the command line (`--option value` or
`--option=value`) or in an env file passed with `--env`; `db-backup --help`
lists them with their env vars. Without `--env`, db-backup reads `.env` from
the directory it runs in if there is one, so don't run it from inside an app
whose `.env` has its own `DB_*` settings.

## Monitoring

Three options POST the outcome of a run to a URL, and can be combined:

| Option | Env var | Sends |
| ------ | ------- | ----- |
| `--ping <url>` | `PING_URL` | On every exit, including runs that fail before any backup starts |
| `--ping-success <url>` | `PING_SUCCESS_URL` | Only when the run succeeds (exit 0) |
| `--ping-failure <url>` | `PING_FAILURE_URL` | Only when the run fails |

A monitor that treats any request as healthy, such as a Laravel Forge
heartbeat, needs `--ping-success`: it then alerts on failed runs as well as
missing ones. `{status}` in a URL is replaced with the exit code, which suits
[healthchecks.io](https://healthchecks.io) style checks with `--ping`. The form
fields are `status`, `host`, `timestamp`, `started_at`, `finished_at`, `path`
and `archives` (a JSON array with each database's size, or the stage that
failed).

A failed run never deletes older backups: retention is skipped, and a dump
that dies part-way has its truncated file removed.

## Restore

```bash
# MySQL / MariaDB
rclone cat r2:my-bucket/database/20261113020000/myapp.sql.gz \
  | gunzip | mysql -u root -p myapp

# PostgreSQL: the dump drops and recreates the database, so connect to another
rclone cat r2:my-bucket/database/20261113020000/myapp.sql.gz \
  | gunzip | psql -U postgres -d postgres -v ON_ERROR_STOP=1
```

A complete dump ends with `-- Dump completed on ...` (MySQL/MariaDB) or
`-- PostgreSQL database dump complete`, so `rclone cat ... | gunzip | tail -n1`
checks a backup without restoring it.

## Development

Lint the scripts with [ShellCheck](https://www.shellcheck.net) and run the
tests before committing, as CI does (`brew install shellcheck`):

```bash
shellcheck db-backup install.sh tests/*.sh
bash tests/args.sh
```

The tests run offline: stub `rclone`, `mysql` and `curl` binaries stand in
for the real ones.

## Releasing

1. Update `VERSION` in `db-backup` and commit.
2. Tag and release: `gh release create v1.2.3 --generate-notes`

Versions follow [semver](https://semver.org), and scheduled upgrades rely on
it. Bump the **major** version for any change that makes an existing command
line, env file or bucket layout behave differently (a removed or renamed
option, a changed default, retention that would keep or delete different
backups), and say what to change in the release notes. New options and fixes
are minor and patch releases.

CI runs shellcheck and the tests, and checks that a release tag matches
`VERSION`. `install.sh` runs straight from `main`, so changes to it take
effect without a release.
