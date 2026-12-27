# My App

TODO: one sentence on what it is for, and its address.

It runs with Docker Compose.
Source and releases: TODO

**Needs:** `docker` with Compose, `restic`, `python3`, `curl`, and for the web address
`cloudflared`.

**Lost data or a new computer? Go to [RESTORE.md](RESTORE.md).**

## What is in this folder

| Name | What it is |
| --- | --- |
| `README.md` | This page |
| `RESTORE.md` | How backups work and how to restore them |
| `app` | The one command for everything. Run `./app` to see the list |
| `backups/` | Local backups, one folder each |
| `system/` | Rarely needed: see below |
| `.env` | App settings and passwords. **Private** |
| `.restic-env` | Keys to the cloud backup. **Private, keep a copy elsewhere** |

In `system/`: `settings.conf` (how many backups to keep, alerts), `container/`
(`compose.yaml`: versions, port, data volumes), `timers/` (when backups run),
`common.sh` (same in every app) and `app.sh` (the part specific to this app).

Changes to these files are recorded with git, except passwords and backups. See
them with `git log` and `git diff`.

The folder can be anywhere. If you move it, run `./app install` and
`./app schedule on` again.

The live data is **not** in this folder. It is in the Docker volumes listed in
`system/container/compose.yaml`, so copying the folder does not copy today's data. Run
`./app backup` first.

## Everyday commands

```sh
./app status                        # is it running, are backups working?
./app restart                       # also: start, stop
docker compose -p myapp logs -n 100 # logs
```

After a change in `system/container/` or `.env`, run `./app restart`.

The app stops for a few seconds during each backup, longer if it has a lot of data.

## Update

Read the release notes first, then:

```sh
./app update <version>
```

This backs up, downloads that version and restarts the app. If it fails, the script
prints how to go back.

It changes only the image of the main service. To update another one, run
`./app backup before-change`, change its version in `system/container/compose.yaml`,
and run `./app start`. Do not do this for a new **main** version of a database
(PostgreSQL 16 to 17): it cannot read the old data. Follow the app's own guide.

## Web address

The app only listens on this computer, at `127.0.0.1:8000` (TODO: the real port). Cloudflare Tunnel makes
it public. The tunnel is managed on the Cloudflare website, under Zero Trust:

```
TODO.example.com  ->  http://localhost:8000   (TODO: the real port)
```

On a new computer, install `cloudflared` with the tunnel token from that website.

## Settings (`.env`)

TODO: what matters, what must never change, and how to reset a lost admin password.

## Backup alerts

`ALERT_URL` in `system/settings.conf` is the address of a check at
<https://healthchecks.io>, with a period of 1 day and a grace time of 3 hours, or 12 if
the computer is not always on. It warns when a backup or the Sunday test fails, when
backups stop, or when the app is not running at backup time. The warning ends after a
good backup, once the problem is solved. `./app status` shows what is wrong.
