# My App

TODO: one sentence on what it is for, and its address.

It is one container, run by Podman as a normal user, not root.
Source and releases: TODO

**Needs:** `podman` 5.3 or newer, `restic`, `python3`, `curl`, and for the web address `cloudflared`.

**Lost data or a new computer? Go to [RESTORE.md](RESTORE.md).**

## What is in this folder

| Name | What it is |
| --- | --- |
| `README.md` | This page |
| `RESTORE.md` | How backups work and how to restore them |
| `app` | The one command for everything. Run `./app` for a menu |
| `backups/` | Local backups, one folder each |
| `system/` | Rarely needed: see below |
| `.env` | App settings and passwords. **Private** |
| `.restic-env` | Keys to the cloud backup. **Private, keep a copy elsewhere** |

In `system/`: `settings.conf` (how many backups to keep, alerts), `container/`
(version, port, data volume), `timers/` (when backups run), `common.sh` (same in
every app) and `app.sh` (the part specific to this app).

The folder can be anywhere. If you move it, run `./app install` and
`./app schedule on` again.

The live data is **not** in this folder. It is in the Podman volume `myapp-data`,
so copying the folder does not copy today's data. Run `./app backup` first.

## Everyday commands

```sh
./app status                        # is it running, are backups working?
./app restart                       # also: start, stop
journalctl --user -u myapp -n 100   # logs
```

After a change in `system/container/` or `.env`, run `./app restart`.

The app stops for a few seconds during each backup, longer if it has a lot of data. A
backup or test may take 1 hour. If one ever gets close to that, raise `TimeoutStartSec` in
`system/timers/`, then run `./app schedule on`. Otherwise every backup fails, and the app
is off for an hour at each try.

## Update

Read the release notes first, then:

```sh
./app update <version>
```

This downloads that version, backs up and restarts the app. If it fails or is cut off,
`./app status` shows how to go back.

If an update works at first but turns out to be bad, go back to the old version and load
the backup from just before the update. Anything entered since then is lost:

```sh
./app update <old version>
./app list                          # find the name that ends in _pre-update
./app restore <name>
```

Use the `_pre-update` backup from before the bad update, not the newest one. The first
command may fail, because many old versions refuse newer data. Then ignore the steps it
shows, which lead back to the bad version, and continue with the next command.

## Web address

The app only listens on this computer. Cloudflare Tunnel makes it public. One tunnel
serves all apps on a computer, with one route per app. It is managed on the Cloudflare
website, under Zero Trust:

```
TODO.example.com  ->  http://localhost:8000   (TODO: the real port)
```

If a new computer replaces this one, install `cloudflared` there with the same tunnel
token, and stop it here. To move only this app, give the new computer its own tunnel and
move this address to it.

## Settings (`.env`)

TODO: what matters, what must never change, and how to reset a lost admin password.

## Backup alerts

`ALERT_URL` in `system/settings.conf` is the address of a check at
<https://healthchecks.io>, with a period of 1 day and a grace time of 3 hours, or 12 if
the computer is not always on. It warns when a backup or the Sunday test fails, when
backups stop, or when the app is not running at backup time. The warning ends after a
good backup, once the problem is solved. `./app status` shows what is wrong.
