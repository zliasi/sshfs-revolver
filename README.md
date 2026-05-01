# sshfs-revolver

Multi-host failover for sshfs mounts: rotate through a list of candidate hosts
like the chambers of a revolver, picking the first one that responds.

`sshfs-revolver` manages an [`sshfs`](https://github.com/libfuse/sshfs) mount
via systemd, handling startup, host probing, automatic failover when the
selected host stops responding, and unmount cleanup. Designed for setups
(such as HPC front-end clusters) where several interchangeable hosts back
the same remote filesystem and any one of them may be down at any time.

A long-running unit keeps `sshfs -f` alive against the currently selected
host. A separate timer probes the mount every 30 seconds with a bounded
`stat` call; if the mount is unresponsive, the unit is restarted and the
wrapper script picks a different host on the way back up.

## Installation

Clone or download the repository:

```
$ git clone https://github.com/zliasi/sshfs-revolver.git
$ cd sshfs-revolver
```

[`sshfs`](https://github.com/libfuse/sshfs) must already be installed and
available in `$PATH`.

### Interactive

Prompts for every required field:

```
$ ./install.sh
```

### Non-interactive

```
$ ./install.sh \
    --remote-user alice \
    --remote-hosts "front01.example.org front02.example.org front03.example.org" \
    --remote-path /home/alice \
    --mountpoint /home/alice/remote \
    --identity-file /home/alice/.ssh/id_ed25519
```

Flags:

```
--remote-user USER      SSH username on the remote host
--remote-hosts HOSTS    Space-separated list of candidate hosts (failover order)
--remote-path PATH      Absolute remote path to mount
--mountpoint PATH       Absolute local mount directory
--identity-file PATH    Absolute path to the SSH private key
--ssh-port PORT         SSH port (default: 22)
--sshfs-options OPTS    Comma-separated sshfs -o options
                        (default: reconnect,ServerAliveInterval=15,ServerAliveCountMax=3)
--probe-timeout SECS    TCP probe timeout in seconds (default: 3)
--no-linger             Do not enable systemd lingering (boot persistence skipped)
--uninstall             Stop, disable, and remove the installed services
--dry-run               Print rendered unit files without installing
--help                  Show help
```

The installer copies wrapper scripts to `~/.local/bin`, renders unit files
into `~/.config/systemd/user`, enables and starts the units, and (unless
`--no-linger` is set) runs `sudo loginctl enable-linger $USER` so the mount
comes back up at boot without an interactive login.

## Dry run

Print the rendered unit files to stdout instead of installing:

```
$ ./install.sh \
    --remote-user alice \
    --remote-hosts "front01 front02" \
    --remote-path /home/alice \
    --mountpoint /home/alice/remote \
    --identity-file /home/alice/.ssh/id_ed25519 \
    --dry-run
```

## Uninstall

```
$ ./install.sh --uninstall
```

Stops, disables, and removes all unit files and wrapper scripts, then
reloads the user systemd daemon. Lingering is left enabled (other services
may rely on it) and can be reverted manually with
`sudo loginctl disable-linger $USER` if desired.

## How it works

Two systemd user units, plus one timer:

- `sshfs-revolver.service` runs the wrapper `sshfs-revolver-mount` in the
  foreground. The wrapper probes each host in `REMOTE_HOSTS` in order with
  a TCP connection to `SSH_PORT` (bounded by `PROBE_TIMEOUT`), then execs
  `sshfs -f` against the first responder. `Restart=always` brings the
  service back if `sshfs` exits.
- `sshfs-revolver-reconnect.timer` fires every 30 seconds.
- `sshfs-revolver-reconnect.service` is a oneshot whose `ExecCondition`
  runs `sshfs-revolver-check`. The check returns success only when the
  mount is *unhealthy* (not mounted, or `stat` does not return within five
  seconds). On unhealthy, `ExecStart` runs
  `systemctl --user restart sshfs-revolver.service`, which causes the
  wrapper to lazy-unmount and re-probe the host list.

This separation means transient connection drops on a healthy host are
absorbed by the sshfs `reconnect` option without service restart, while a
permanently unreachable host triggers a host swap within roughly one timer
period.

## Directory structure

- `bin/` -- wrapper scripts (`sshfs-revolver-mount`, `sshfs-revolver-check`)
- `user/` -- systemd user unit templates with placeholders that the
  installer replaces at install time

## Status and logs

```
$ systemctl --user status sshfs-revolver.service
$ systemctl --user list-timers
$ journalctl --user-unit sshfs-revolver -f
$ journalctl --user-unit sshfs-revolver-reconnect -f
```

To force a re-probe (useful when the current host is degraded but not yet
hung enough to fail the health check):

```
$ systemctl --user restart sshfs-revolver.service
```
