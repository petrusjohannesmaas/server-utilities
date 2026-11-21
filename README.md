# server-utilities

A set of small Bash utilities for looking after a Linux server. Each command
does one job, logs to stderr, prints its report to stdout, and works from cron
or systemd. There is no daemon and no database.

The scripts share config loading, logging, dry-run handling and confirmation
prompts from `shared/lib.sh`. Runtime files default to
`~/.local/state/server-utils` and can be moved anywhere with the config file.

## Layout

```
server-utilities/
├── bin/server-utils        # one entry point for every command
├── backup/                 # encrypted upload and verification
├── benchmarking/           # sysbench wrapper and sample result
├── deployment/             # config sync, snapshots, rollback
├── etc/                    # config and manifest examples
├── examples/               # cron and systemd units
├── maintenance/            # log rotation, temp purge, user cleanup
├── monitoring/             # resource, service, disk and URL checks
├── network/                # port scan and bandwidth logger
├── security/               # auth logs, firewall and certificate checks
├── shared/lib.sh           # shared Bash helpers
├── tests/                  # test runner and test files
├── Makefile
└── README.md
```

The original flat scripts moved into this layout:

- `server-stats.sh` is now `monitoring/server-stats.sh`.
- `web-server-status.sh` is now `monitoring/url-check.sh`.
- `benchmark.sh` is now `benchmarking/benchmark.sh`.
- The old sample result is in `benchmarking/results/`.

## Requirements

Bash 4.4 or newer and the usual GNU tools (`awk`, `find`, `sed`, `grep`,
`gzip`, `tar`, `df`, `ps`, `stat`).

Commands use these tools when they need them:

| Tool | Used by |
| --- | --- |
| `curl` | `url-check` |
| `openssl` | `cert-check`, `remote-sync`, `verify-backup` |
| `rsync`, `ssh` | `config-sync`, `remote-sync`, directory restores in `rollback` |
| `rclone` | `remote-sync --backend rclone` |
| `nft` or `iptables-save` | `firewall-sync` |
| `ss` | `port-scan` local mode |
| `systemctl` | `service-watchdog` when systemd is running |
| `lsof` | `log-rotate` (optional, skips files that are still open) |
| `zstd` | `snapshot --compression zstd` |
| `sysbench` | `benchmark` |
| `lshw`, `lscpu` | `benchmark` hardware section (optional) |
| `deborphan` | `user-cleanup` package report (optional) |

## Quick start

```bash
git clone git@github.com:petrusjohannesmaas/server-utilities.git
cd server-utilities

./bin/server-utils list
./bin/server-utils resource-monitor --stdout
./bin/server-utils disk-space
```

Copy the config example before relying on the defaults:

```bash
cp etc/server-utils.conf.example etc/server-utils.conf
```

## Configuration

Every command that reads settings accepts `--config FILE`. Without it, the
scripts look for `etc/server-utils.conf` in the repository, then for
`/etc/server-utils/server-utils.conf`. The config file is optional.

Values are read as literal text. There is no shell expansion, so write absolute
paths and do not use `$HOME` or `~`. A value may be quoted to keep spaces or a
`#`. Environment variables override the file, which is useful for one-off runs:

```bash
STATE_DIR=/tmp/server-utils-state ./bin/server-utils disk-space
```

The config example covers every setting. The main ones are `STATE_DIR`,
`LOG_DIR`, the service and URL lists, disk thresholds, certificate hosts, sync
paths, snapshot paths, retention counts, the backup target and the passphrase
file.

`remote-sync` and `verify-backup` need an encryption passphrase. Prefer a file
readable only by the account that runs the job:

```bash
sudo install -d -m 700 /etc/server-utils
sudo install -m 600 /dev/null /etc/server-utils/backup.pass
sudo editor /etc/server-utils/backup.pass
```

## Commands

Run `server-utils COMMAND --help` for the options of any command.

### Monitoring

| Command | What it does | Notes |
| --- | --- | --- |
| `resource-monitor` | Appends CPU, load, memory, swap and per-mount disk usage to CSV. | One sample takes `--interval` seconds. Use `--count 0` under systemd. |
| `service-watchdog` | Checks systemd services and restarts failed ones. | Logs every failure with a timestamp. Exits 4 when a service stays down. |
| `disk-space` | Reports filesystem use and exits 3 or 4 above thresholds. | `--cleanup` deletes old `*.log`, `*.gz`, `*.old` and `*.tmp` files while a threshold is crossed. |
| `server-stats` | Prints a one-off CPU, memory, disk and top-process report. | The interactive counterpart to `resource-monitor`. |
| `url-check` | Requests URLs and logs their HTTP status. | Exits 4 when a URL is down. `--notify` uses `notify-send` on a desktop. |

`resource-monitor` CSV columns:

```
timestamp,host,load1,cpu_pct,mem_total_mib,mem_used_mib,mem_available_mib,
mem_pct,swap_total_mib,swap_used_mib,swap_pct,mount,disk_total_gib,
disk_used_gib,disk_available_gib,disk_pct
```

### Security

| Command | What it does | Notes |
| --- | --- | --- |
| `log-analyzer` | Summarises failed logins, invalid users, accepted logins, PAM and sudo failures. | Reads plain or `.gz` logs. Exits 3 or 4 at configured failure counts. |
| `firewall-sync` | Backs up, lists, diffs and restores nftables or iptables rules. | `backup` and `restore` usually need root. Read the restore warning. |
| `cert-check` | Reads leaf certificates and reports days until expiry. | Exits 3 below the warning threshold and 4 when expired or critical. |

`firewall-sync restore` can lock you out of SSH. Keep a second session open,
run `firewall-sync show` first, and remember that nftables restore appends rules
unless you pass `--flush`.

### Deployment

| Command | What it does | Notes |
| --- | --- | --- |
| `config-sync` | Pushes local files to hosts in a manifest with rsync. | Relative paths resolve from the manifest directory. Use `--dry-run` first. |
| `snapshot` | Creates a tar archive of selected paths with a SHA-256 file and manifest. | Paths are stored without the leading slash. Prunes old snapshots with `--keep`. |
| `rollback` | Stores and restores previous versions of files or directories. | A directory restore uses `rsync --delete`, so files added later are removed. |

A sync manifest is pipe separated:

```
local/path | user@host | /remote/path
```

The local path may start with `~/`. The remote path is passed to rsync
unchanged. See `etc/sync.conf.example`.

### Maintenance

| Command | What it does | Notes |
| --- | --- | --- |
| `log-rotate` | Compresses logs past `--compress-after` and deletes `.gz` files past `--delete-after`. | Skips open files when `lsof` is installed. Use `--yes` for unattended deletion. |
| `user-cleanup` | Reports inactive accounts, stale home directories and orphaned packages. | `--lock` and `--remove` require root. Removal archives the home directory first. |
| `tmp-purge` | Deletes files older than `--days` from temp or cache directories. | `--dirs` also removes empty directories. Refuses `/`. |

`user-cleanup --remove` writes a checksummed archive under
`USER_CLEANUP_ARCHIVE_DIR` before calling `userdel -r`. It refuses accounts
with UID 0, system accounts, and accounts with running processes.

### Network

| Command | What it does | Notes |
| --- | --- | --- |
| `port-scan` | Lists local listening sockets with `ss`, or probes a remote host over TCP. | Remote scans run one port at a time. Keep `--timeout` small. |
| `bandwidth-logger` | Appends per-interface byte and rate counters to CSV. | Samples for `--interval` seconds. `--count 0` runs continuously. |

`bandwidth-logger` CSV columns:

```
timestamp,host,interface,rx_bytes,tx_bytes,rx_bytes_per_sec,tx_bytes_per_sec
```

### Backups

| Command | What it does | Notes |
| --- | --- | --- |
| `remote-sync` | Archives a path, encrypts it with AES-256, verifies it, and uploads it with rsync or rclone. | Uploads the archive and its `.sha256` file. The remote directory must exist. |
| `verify-backup` | Checks the checksum, decrypts, lists and optionally extracts a backup. | `--test-restore` extracts to a temporary directory and removes it. |

`remote-sync` names archives `NAME-TIMESTAMP.tar.gz.enc`. It keeps the local
archive with `--keep-local`, otherwise it deletes it after a successful upload.
The passphrase can come from a file, an environment variable, or an interactive
prompt; a file is the safest choice.

### Benchmarking

| Command | What it does | Notes |
| --- | --- | --- |
| `benchmark` | Runs sysbench CPU, memory and file I/O tests and writes a report. | Uses a temporary directory for the file I/O test. `--dry-run` works without sysbench. |

## Exit codes

| Code | Meaning |
| --- | --- |
| 0 | Success, or a check found nothing wrong. |
| 1 | Runtime error, or a verification or cleanup failed. |
| 2 | Usage error, such as an unknown option or a bad value. |
| 3 | A warning threshold was crossed. |
| 4 | A critical threshold was crossed, a check failed, or a service is down. |

Codes 3 and 4 let cron wrappers or monitoring systems alert without parsing
text.

## Safety

Destructive commands support `--dry-run`. Where a command deletes data it also
supports `--yes`, and without a terminal it refuses to guess:

- `disk-space --cleanup` only deletes old files while a filesystem is at or
  above the warning threshold.
- `log-rotate` only deletes compressed files that match the configured patterns
  and are past `--delete-after`.
- `tmp-purge` only deletes regular files, refuses `/`, and removes directories
  only when `--dirs` is given and they are empty.
- `config-sync --delete` asks once before the first entry.
- `firewall-sync restore` asks for confirmation and warns about lockout.
- `rollback restore` saves the current target before replacing it unless
  `--no-save-current` is given.
- `user-cleanup --remove` archives the home directory before deleting anything.

`snapshot` stores paths without the leading slash. Inspect an archive before
extracting it:

```bash
tar -tzf snapshot.tar.gz | head
```

## Scheduling

`examples/cron/server-utils` is an `/etc/cron.d` file with sample jobs.
`examples/systemd/` has units for continuous resource and bandwidth logging and
a timer for the service watchdog.

Install the cron file with:

```bash
sudo cp examples/cron/server-utils /etc/cron.d/server-utils
sudo chmod 644 /etc/cron.d/server-utils
```

The systemd units assume `/usr/local/bin/server-utils` and
`/etc/server-utils/server-utils.conf`.

## Install

```bash
sudo make install PREFIX=/usr/local
```

This copies the tree to `/usr/local/lib/server-utils` and creates
`/usr/local/bin/server-utils`. It does not overwrite an existing config or
create a passphrase file.

Create a system config from the example:

```bash
sudo install -d -m 700 /etc/server-utils
sudo install -m 600 etc/server-utils.conf.example /etc/server-utils/server-utils.conf
```

`make uninstall` removes the installed tree and the symlink.

## Development

```bash
make check    # bash -n on every script
make lint     # shellcheck
make test     # syntax check and the test suite
```

The tests run as a normal user, use temporary directories, and do not touch
system files. A few tests need `curl`, `rsync` and `python3`; those checks are
skipped only where the test says so. Tests that need systemd, a firewall tool or
root are limited to read-only paths or skipped.

## License

See `LICENSE`.
