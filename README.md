# server-utilities

server-utilities is a set of Bash scripts for monitoring, securing, backing up and benchmarking a Linux server. One entry point, `server-utils`, runs every script, and each script writes its report to stdout, logs to stderr and exits 3 or 4 when a warning or critical threshold is crossed.

## Requirements

- Bash 4.4 or later and the GNU core tools (`awk`, `find`, `sed`, `grep`, `gzip`, `tar`, `df`, `ps`, `stat`).
- Some commands use more tools when they need them, such as `curl`, `openssl`, `rsync`, `ssh`, `rclone`, `nft` or `iptables-save`, `ss`, `systemctl`, `zstd` and `sysbench`.

## Install

```bash
git clone https://github.com/petrusjohannesmaas/server-utilities.git
cd server-utilities
sudo make install PREFIX=/usr/local
```

`make install` copies the tree to `PREFIX/lib/server-utils` and links `PREFIX/bin/server-utils`. `make uninstall` removes both. You can also run `./bin/server-utils` from the clone without installing.

## Usage

```bash
server-utils list
server-utils disk-space --warn 85 --critical 95
server-utils resource-monitor --stdout
server-utils remote-sync --source /etc --remote backup@host:/srv/backups/ --dry-run
server-utils COMMAND --help
```

| Command | Description |
| --- | --- |
| Monitoring | `resource-monitor`, `service-watchdog`, `disk-space`, `server-stats` and `url-check` log resource use, restart failed services and check disks and URLs. |
| Security | `log-analyzer`, `firewall-sync` and `cert-check` summarise auth logs, back up and restore firewall rules and report certificate expiry. |
| Deployment | `config-sync`, `snapshot` and `rollback` push files to hosts, archive paths with checksums and restore earlier versions. |
| Maintenance | `log-rotate`, `user-cleanup` and `tmp-purge` compress and delete old logs, report unused accounts and clear temp files. |
| Network | `port-scan` and `bandwidth-logger` list or probe open ports and log interface traffic to CSV. |
| Backups | `remote-sync` and `verify-backup` encrypt and upload archives with AES-256 and test that they decrypt. |
| Benchmarking | `benchmark` runs sysbench CPU, memory and file I/O tests. |

`disk-space --cleanup`, `log-rotate`, `tmp-purge` and `user-cleanup` accept `--dry-run` and `--yes`. Without a terminal they refuse to delete anything unless you pass `--yes`. `examples/` holds a cron file and systemd units.

## Configuration

Every command except `server-stats` and `benchmark` accepts `--config FILE`. Without it, the scripts read `etc/server-utils.conf` in the repository, then `/etc/server-utils/server-utils.conf`. Start from `etc/server-utils.conf.example`, which lists every key. Values are literal text with no shell expansion. An environment variable with the same name overrides the file.

| Key or variable | Description | Default |
| --- | --- | --- |
| `STATE_DIR` | Directory for CSV files, snapshots and other state | `$XDG_STATE_HOME/server-utils`, or `~/.local/state/server-utils` |
| `LOG_DIR` | Directory for log files | `STATE_DIR/logs` |
| `DISK_WARN_PERCENT` | `disk-space` warning threshold | 80 |
| `DISK_CRITICAL_PERCENT` | `disk-space` critical threshold | 90 |
| `CERT_WARN_DAYS` | `cert-check` warning threshold in days | 30 |
| `CERT_CRITICAL_DAYS` | `cert-check` critical threshold in days | 7 |
| `BACKUP_BACKEND` | Upload tool for `remote-sync`: `rsync` or `rclone` | `rsync` |
| `BACKUP_PASSPHRASE_FILE` | File whose first line is the backup passphrase | None |
| `SERVER_UTILS_BACKUP_PASSPHRASE` | Backup passphrase from the environment, used when no file is set | None |

## Build and test

```bash
make check
make lint
make test
```

`make check` runs `bash -n` on every script, `make lint` runs shellcheck and `make test` runs the check and then the tests in `tests/`.

## Licence

GPL-3.0. See [LICENSE](LICENSE).
