# sshfs-revolver

Multi-host failover for sshfs mounts: rotate through a list of candidate hosts, picking the first one that accepts a login.

`sshfs-revolver` manages [`sshfs`](https://github.com/libfuse/sshfs) mounts
via systemd, handling startup, host probing, automatic failover when the
selected host stops responding, and unmount cleanup. Designed for setups
(such as HPC front-end clusters) where several interchangeable hosts back
the same remote filesystem and any one of them may be down at any time.

Any number of mounts can run side by side as named instances of a
templated unit. Each instance has its own host list, remote user, key,
options, and failover state, so different mounts can target entirely
unrelated systems.

Per instance, a long-running unit keeps `sshfs -f` alive against the
currently selected host. A separate timer probes the mount every 30
seconds with a bounded `stat -f` call. If the mount is unresponsive, the
unit is restarted and the wrapper script picks a different host on the way
back up: the previous host is remembered in a runtime state file and
demoted to the back of the probe order, so a host that accepts connections
but cannot sustain a mount does not get re-selected in a loop.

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

Run once per mount; `--name` identifies the instance:

```
$ ./install.sh \
    --name work \
    --remote-user dennis \
    --remote-hosts "front01.example.org front02.example.org front03.example.org" \
    --remote-path /home/dennis \
    --mountpoint /home/dennis/remote \
    --identity-file /home/dennis/.ssh/id_ed25519
```

A second instance may use a different remote user, key, and host list:

```
$ ./install.sh \
    --name archive \
    --remote-user dl7xb \
    --remote-hosts "store01.example.org store02.example.org" \
    --remote-path /archive/dl7xb \
    --mountpoint /home/dennis/archive \
    --identity-file /home/dennis/.ssh/id_ed25519_archive
```

Flags:

```
--name NAME             Instance name (default: default)
--remote-user USER      SSH username on the remote host
--remote-hosts HOSTS    Space-separated list of candidate hosts (failover order)
--remote-path PATH      Absolute remote path to mount
--mountpoint PATH       Absolute local mount directory
--identity-file PATH    Absolute path to the SSH private key
--ssh-port PORT         SSH port (default: 22)
--sshfs-options OPTS    Comma-separated sshfs -o options
                        (default: reconnect,ServerAliveInterval=15,
                        ServerAliveCountMax=3,ConnectTimeout=10,
                        StrictHostKeyChecking=accept-new)
--probe-timeout SECS    ssh probe ConnectTimeout in seconds (default: 3)
--no-linger             Do not enable systemd lingering (boot persistence skipped)
--uninstall             Remove one instance (with --name) or everything
--dry-run               Print rendered unit and config files without installing
--help                  Show help
```

The installer copies wrapper scripts to `~/.local/bin`, renders the unit
templates into `~/.config/systemd/user`, writes the instance configuration
to `~/.config/sshfs-revolver/NAME.env`, enables and starts the instance,
and (unless `--no-linger` is set) runs `sudo loginctl enable-linger $USER`
so mounts come back up at boot without an interactive login. The unit
templates and wrapper scripts are shared; reinstalling for a new instance
only adds an environment file and enables another pair of unit instances.

## Dry run

Print the rendered unit and config files to stdout instead of installing:

```
$ ./install.sh \
    --name work \
    --remote-user dennis \
    --remote-hosts "front01 front02" \
    --remote-path /home/dennis \
    --mountpoint /home/dennis/remote \
    --identity-file /home/dennis/.ssh/id_ed25519 \
    --dry-run
```

## Uninstall

Remove a single instance (shared units and scripts are kept):

```
$ ./install.sh --uninstall --name work
```

Remove everything: every instance found in `~/.config/sshfs-revolver/`,
the unit templates, legacy pre-templating units, and the wrapper scripts:

```
$ ./install.sh --uninstall
```

Lingering is left enabled (other services may rely on it) and can be
reverted manually with `sudo loginctl disable-linger $USER` if desired.

## How it works

Two templated systemd user units, plus a templated timer; the instance
name (the part after `@`) selects the configuration file
`~/.config/sshfs-revolver/NAME.env`:

- `sshfs-revolver@NAME.service` runs the wrapper `sshfs-revolver-mount`
  in the foreground. The wrapper probes each host in `REMOTE_HOSTS` with
  an authenticated non-interactive ssh login (`BatchMode`,
  `ConnectTimeout` set to `PROBE_TIMEOUT`, additionally bounded by an
  outer `timeout` so a hung sshd cannot stall the probe), then execs
  `sshfs -f` against the first host that accepts the login. A host that
  accepts TCP but has a wedged or rejecting sshd is skipped.
  `Restart=always` brings the service back if `sshfs` exits, with backoff
  up to 60 seconds while every host is down.
- On each start the wrapper records the selected host in
  `$XDG_RUNTIME_DIR/sshfs-revolver-$USER-NAME.last-host` and demotes the
  previously recorded host to the back of the probe order. Restarts
  almost always mean the previous host failed, so a host that passes the
  probe but cannot sustain a mount is not re-selected in a loop. The
  state file is per instance and lives in the runtime directory, so the
  configured failover order is restored at reboot.
- `sshfs-revolver-reconnect@NAME.timer` fires every 30 seconds and
  activates the matching check instance.
- `sshfs-revolver-reconnect@NAME.service` is a oneshot whose
  `ExecCondition` runs `sshfs-revolver-check` against the instance's
  mountpoint. The check returns success only when the mount is unhealthy
  (not mounted, or `stat -f` does not return within five seconds; statfs
  is used because plain `stat` can be answered from the kernel attribute
  cache). On unhealthy, `ExecStart` restarts `sshfs-revolver@NAME`,
  which causes the wrapper to lazy-unmount and re-probe the host list.

This separation means transient connection drops on a healthy host are
absorbed by the sshfs `reconnect` option without service restart, while a
permanently unreachable host triggers a host swap within roughly one timer
period plus the service stop timeout (`TimeoutStopSec=10`, so a hung
`sshfs` cannot stall the swap for systemd's default 90 seconds).

Host keys of candidate hosts are accepted on first contact
(`StrictHostKeyChecking=accept-new` in both the probe and the default
sshfs options), since a mount running under systemd has no terminal to
answer the usual prompt. Already-known keys that change are still
rejected.

## Structure

- `bin/` -- management CLI (`sshfs-revolver`) and wrapper scripts
  (`sshfs-revolver-mount`, `sshfs-revolver-check`)
- `user/` -- templated systemd user units; the installer substitutes
  binary paths at install time, and per-instance configuration is read
  from `~/.config/sshfs-revolver/NAME.env` via `EnvironmentFile`

## Management

The installed `sshfs-revolver` command manages instances. The instance
name may be omitted for every command when exactly one instance is
installed.

```
$ sshfs-revolver status [NAME]        service, timer, selected host, mount health
$ sshfs-revolver list                 installed instance names
$ sshfs-revolver start [NAME]         start mount and health check timer
$ sshfs-revolver stop [NAME]          stop both until next start or boot
$ sshfs-revolver restart [NAME]       force a host re-probe
$ sshfs-revolver enable [NAME]        enable at boot and start now
$ sshfs-revolver disable [NAME]       disable at boot and stop now
$ sshfs-revolver logs [NAME] [ARGS]   mount unit journal; ARGS go to journalctl
```

Example status output:

```
$ sshfs-revolver status
NAME             SERVICE    TIMER      HOST                         MOUNTPOINT               MOUNT
work             active     active     front02.example.org          /home/dennis/remote      healthy
```

`restart` is the way to force a host swap when the current host is
degraded but not yet hung enough to fail the health check. The
underlying units remain plain systemd, so `systemctl --user` and
`journalctl --user-unit sshfs-revolver@NAME` work as usual.
