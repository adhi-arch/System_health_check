# system_health_check.sh

A single-file Bash script that runs a health check on a Linux host and reports on its network configuration. It prints each result as `OK`, `WARN`, or `FAIL`, finishes with an overall status, and exits with a code that cron jobs and monitoring tools can act on.

## Features

- **System:** hostname, OS, kernel, uptime, and pending reboot detection
- **CPU:** load average relative to core count, plus utilisation sampled from `/proc/stat`
- **Memory:** RAM and swap usage with configurable thresholds
- **Disks and inodes:** usage per mount point, skipping virtual filesystems
- **Processes:** top consumers by CPU
- **Services:** failed systemd units, plus checks on named services you specify
- **Security signals:** failed SSH login attempts in the last 24 hours, active sessions, and firewall detection (ufw, firewalld, nftables, or iptables)
- **Network:** interfaces, default route, DNS servers, gateway, internet reachability, DNS resolution, HTTP(S) access, listening ports, and established connections
- **Exit codes** for automation: `0` healthy, `1` degraded, `2` critical, `64` usage error

## Requirements

- Linux with Bash 4.0 or later
- Standard utilities: `awk`, `sed`, `grep`, `ps`, `df`, `ping`, `getent`
- Optional, used when present: `systemctl`, `journalctl`, `ss`, `ip`, `curl`, `ufw`, `firewall-cmd`, `nft`, `iptables`

Checks that need elevated privileges, such as reading the firewall state, listing process names for sockets, and reading the journal, work best with `sudo`. The script reports when it may need root instead of failing silently.

## Installation

Clone the repository or download the script directly:

```bash
git clone https://github.com/<your-username>/<your-repo>.git
cd <your-repo>
chmod +x system_health_check.sh
```

Or fetch just the script:

```bash
curl -O https://raw.githubusercontent.com/<your-username>/<your-repo>/main/system_health_check.sh
chmod +x system_health_check.sh
```

## Usage

```bash
# Full report
sudo ./system_health_check.sh

# Include public IP lookup (contacts a third-party service)
sudo ./system_health_check.sh -p

# Show help
./system_health_check.sh -h
```

### Customising thresholds and checks

All settings are environment variables, so you can override them without editing the script:

```bash
SERVICES="nginx postgresql" DISK_WARN=90 sudo ./system_health_check.sh
PING_TARGET=8.8.8.8 HTTP_TEST_URL=https://example.org ./system_health_check.sh
```

| Variable | Default | Description |
|---|---|---|
| `CPU_WARN` | `80` | CPU utilisation warning threshold (%) |
| `MEM_WARN` | `85` | Memory usage warning threshold (%) |
| `SWAP_WARN` | `50` | Swap usage warning threshold (%) |
| `DISK_WARN` | `85` | Disk usage warning threshold (%) |
| `INODE_WARN` | `85` | Inode usage warning threshold (%) |
| `LOAD_WARN_RATIO` | `1.0` | 1-minute load divided by core count that triggers a warning |
| `FAILED_SSH_WARN` | `50` | Failed SSH logins in 24h that trigger a warning |
| `SERVICES` | *(empty)* | Space-separated systemd units to verify |
| `PING_TARGET` | `1.1.1.1` | External host for the reachability test |
| `DNS_TEST_HOST` | `example.com` | Hostname used for the DNS resolution test |
| `HTTP_TEST_URL` | `https://www.gnu.org` | URL used for the HTTP(S) test |

## Sample Output

```
System Report  -  Wed Dec 16 10:14:02 IST 2026

== System ==
  Host:     web-01.example.com
  OS:       Ubuntu 24.04.1 LTS
  Kernel:   6.8.0-45-generic
  Uptime:   up 12 days, 3 hours
  [ OK ] No reboot pending

== CPU & Load ==
  Load avg: 0.42 0.38 0.35  (cores: 4)
  [ OK ] Load within capacity
  [ OK ] CPU utilisation 12%

...

== Summary ==
  Host: web-01   Time: 2026-12-16 10:14:08 IST
  HEALTHY: all checks passed
```

## Exit Codes

| Code | Meaning | Typical use |
|---|---|---|
| `0` | Healthy, no warnings or failures | Normal operation |
| `1` | Degraded, one or more warnings | Investigate soon |
| `2` | Critical, one or more failures | Alert immediately |
| `64` | Invalid command-line option | Script usage error |

## Scheduling with cron

Run the check every 15 minutes and log the output:

```bash
*/15 * * * * /opt/system_health_check/system_health_check.sh >> /var/log/system_health_check.log 2>&1
```

Alert only when the exit code is non-zero:

```bash
*/15 * * * * /opt/system_health_check/system_health_check.sh > /tmp/system_health_check.out 2>&1 || mail -s "system_health_check alert on $(hostname)" ops@example.com < /tmp/system_health_check.out
```

## Limitations

- Linux only. The script depends on `/proc` and GNU-style utilities, so it will not run on macOS or BSD without changes.
- The firewall check is heuristic. A rule count of more than three in `iptables` is a rough signal, not proof of a working policy, so verify manually on critical hosts.
- The SSH failure count depends on journald and the `ssh`/`sshd` unit names. Hosts that log to files only will show zero.
- The CPU sample takes one second to collect.

## Contributing

1. Fork the repository and create a feature branch.
2. Run `shellcheck system_health_check.sh` and fix any warnings before opening a pull request.
3. Test on at least one Debian-based and one RHEL-based system if you change package or service handling.
4. Open a pull request describing the change and why it is needed.

## Roadmap

- JSON output for SIEM ingestion or the Prometheus textfile collector
- A `--quiet` mode that prints only warnings and failures, for cron
- TLS certificate expiry checks for local services

## Security Notes

Run the script with the least privilege that gives the results you need. The public IP lookup (`-p`) sends a request to a third-party service, so leave it off on production or air-gapped hosts. Review the script before running it with `sudo`, as with any script that reads system state.

## License

Released under the MIT License. See [LICENSE](LICENSE) for details.
