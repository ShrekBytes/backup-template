# Template for self-hosted apps with backups

A way to run self-hosted apps on Linux with Podman or Docker, with tested backups on the
computer and in the cloud. Every app gets the same layout and the same commands. To add
an app, copy `new-app/` and follow the steps below.

| Your app | Use |
| --- | --- |
| One container, all data in one volume | Podman: `new-app/` as it is |
| Several containers, or a separate database | Docker: `new-app/` plus the files in `docker/` |

Both can be used on the same computer. If you have the choice, prefer Podman: it runs
without root.

**Install first:** Podman, or Docker and Docker Compose. Also `restic`, `python3` and
`curl`. For Docker, your user must be in the `docker` group.

## If you are an AI assistant

When asked to set up an app with this template:

1. Choose Podman or Docker from the table above, unless the user already chose.
2. Follow "Add a new app" below from step 1 to 10. Make the app folder next to this one,
   and do not change this one.
3. Do everything yourself except what needs the user: anything with `sudo`, the first
   login (7), the cloud bucket and keys (5, 6), alerts (8), looking at the app after the
   restore (9) and the web address (10). Say exactly what to click. Never ask for keys or
   passwords in the chat: let the user put them in the files.
4. Run every check in step 9 and report the real results, including what you skipped.

Never print the contents of `.env` or `.restic-env`, also not with
`docker compose config`. Do not touch other apps. Before
changing an app that has data, back it up.

## Overview

- **One folder per app**, holding everything about it: guides, settings, container
  files, scripts and backups. It works from any place and under any name, so it can
  be copied to another computer.
- **One command, `./app`**, the same in every app: `status`, `backup`, `restore`,
  `update` and so on.
- **Backups** run every day at 13:15, into `backups/` and encrypted to the cloud.
- **Every Sunday** the cloud copy is downloaded and really started, as a test.
- **An alert** is sent when a backup or test fails, when backups stop, or when the app
  is not running at backup time.
- **The cloud keys are also kept somewhere else**, such as on paper or in a password
  manager, so a dead or stolen computer loses nothing.

## What an app folder looks like

```
README.md        everything about this app
RESTORE.md       how backups work, how to restore          (same in every app)
app              the one command                           (same in every app)
backups/         one folder per backup, with date and time
system/          rarely needed
  app.sh           how to start, back up, restore and update THIS app
  common.sh        shared helpers                          (same in every app)
  settings.conf    how many backups to keep, alert address
  container/       container files: version, port, data
  timers/          when backups and tests run
.env             the app's settings and passwords          (private)
.restic-env      keys to the cloud backup                  (private, keep a copy elsewhere)
.gitignore       keeps private files out of git            (same in every app)
.status/         made by the scripts, not backed up
```

The live data is in Podman or Docker volumes, not in the folder. `./app backup` copies it in.

## Rules

1. The folder must work from any path. Never write its path in a file: the scripts
   find it themselves. Files that Podman and systemd want elsewhere are symlinks
   into the folder, made by `./app install`.
2. Change the app to fit this layout, not the layout to fit the app.
3. Few files, clear names, short comments that say why.
4. Files marked "same in every app" stay identical. If one must change, change it
   in every app and in `new-app/`, and test it.
5. Run `./app` as a normal user, never as root.
6. Listen on `127.0.0.1` only. Cloudflare Tunnel makes the app public.
7. Pin the exact version. Never use `latest`, and never update automatically.
8. Passwords only in `.env` and `.restic-env`: never in git, a README or a chat.
9. One git repository per app, one cloud bucket per app, one alert per app.
10. **A backup counts only after it has been restored.** See step 9 below.

## Add a new app

Read the app's own documentation first. Find out: the image and its newest stable
version, its port, where it keeps **all** its data, which database it uses, how it
wants to be backed up, and which settings it needs.

**1. Copy the template.** Run this in the folder that contains `backup-template`. Use
a short name with only `a-z`, `0-9` and `-`, and a title without `/` or `&`. The commands
on this page are for `bash`; in another shell, such as fish, type `bash` first.

```bash
name=vaultwarden; title="Vaultwarden"
cp -r backup-template/new-app "$name"
# Only for Docker, the next two lines:
rm "$name"/system/container/*
cp -r backup-template/docker/. "$name"/
# For both:
cd "$name"
for f in system/*/myapp*; do mv "$f" "${f/myapp/$name}"; done
grep -rlE 'myapp|My App' . | xargs sed -i "s/My App/$title/g; s/myapp/$name/g"
```

**2. Fill in `system/container/`:** image and version, data folder, a free port
(`ss -ltn` shows the used ones). For Docker, move the services from the app's own
`compose.yaml` into this one, and keep every folder with data in a named volume. A
password that several services need goes in `.env`, and `${NAME}` in `compose.yaml`.
Write versions out in full, without variables.

**Check the size.** Every backup is a full copy, and about 30 are kept. If the app will
hold more than a few GB, lower the `KEEP_` values in `system/settings.conf`, and raise
`TimeoutStartSec` in `system/timers/`, which stops a backup or test after 1 hour. The
Sunday test also needs as much free space as `backups/` takes, for a short time.

**3. Check `system/app.sh`.** Set `CHECK_PATH` to a page that only works when the app is
healthy, not just a page that always answers. The scripts open it on the first port in
`system/container/` and wait 90 seconds at most. A redirect counts as healthy.

- Podman: put settings in `.env`, not in the `.container` file. If something must go there
  (`User=`, `Exec=`), add it to `app_try` as well; the test stops with a message until
  you do. For more than one volume, use Docker.
- Docker: set `WEB_SERVICE` to the service that people open. The scripts refuse
  most setups that a backup would miss, but check yourself that every data folder of the
  app has a volume at the right path.

**4. Create `.env`** with the app's settings, one `NAME=value` per line and no
quotes, then `chmod 600 .env`. It must exist, even if it is empty. For new passwords use
only letters and digits, for example from `openssl rand -hex 32`.

**5. Create the cloud bucket.** On the cloud provider's website, create a private
bucket and a key that can read and write only that bucket. Any S3-compatible storage
works, for example:

| Cloud | Address (`RESTIC_REPOSITORY`) | Region (`AWS_DEFAULT_REGION`) |
| --- | --- | --- |
| Backblaze B2 | `s3:https://s3.<region>.backblazeb2.com/<bucket>` | `<region>` |
| Cloudflare R2 | `s3:https://<account id>.r2.cloudflarestorage.com/<bucket>` | `auto` |

On Backblaze, set the bucket to keep prior versions for 30 days.

**6. Create `.restic-env`** and `chmod 600` it. `openssl rand -base64 32` makes a
good `RESTIC_PASSWORD`. **Save all five values outside this computer now**, on paper or
in a password manager. Without that password nobody can open the cloud backup.

```sh
export RESTIC_REPOSITORY='...'
export AWS_DEFAULT_REGION='...'
export AWS_ACCESS_KEY_ID='...'
export AWS_SECRET_ACCESS_KEY='...'
export RESTIC_PASSWORD='...'
```

Then create the empty cloud backup, once: `( . ./.restic-env; restic init )`

**7. Start it:** `sudo loginctl enable-linger $USER` (once per computer, so that apps and
backups run without logging in), then `./app install`. Set up the app's first user.
After a change in `system/container/` or `.env`, run `./app restart`.

**8. Alerts.** Create a check at <https://healthchecks.io>, period 1 day, grace time
3 hours, or 12 hours if the computer is not always on. Put its address in `ALERT_URL` in
`system/settings.conf`. Test it: `curl <address>/fail` must send you an alert. The next
backup clears it.

**9. Prove that the backup works.** Put something recognisable in the app first.

```sh
./app backup
./app test          # downloads the cloud copy and starts it
./app restore       # then look: is everything still there? (--yes: do not ask)
```

Before you rely on the app, also follow "Start again on a new computer" in `RESTORE.md`
on another computer. Do not run `./app schedule on` there.

**10. Finish:**

- `./app schedule on`, then `./app status` must show everything working.
- Fill in every `TODO` in `README.md`.
- Add the web address in Cloudflare Tunnel.
- `git init`, `git add -A`, and check with `git status` that `.env`, `.restic-env`
  and `backups/` are not listed. Then commit.

## If the app must not stop

Both versions stop the app while they copy its data: usually seconds, longer for a lot of
data. The copy is then always consistent, also for databases.

If that does not suit the app, change `system/app.sh`: use the database's own backup tool
in `app_dump`, and load the result in `app_load` (`pg_dump` for PostgreSQL, `mariadb-dump`
for MariaDB, `.backup` for SQLite). Never copy the files of a running database. Also copy
what the database does not contain: uploaded files, and keys the app needs to read its
data.

Call `data_unfinished` before replacing data and `data_complete` after, unless the app
replaces it in one step. In `app_try`, put `--label "$TEST_LABEL"` on everything you
create, or it is not cleaned up.
