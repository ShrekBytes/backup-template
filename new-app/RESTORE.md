# Backup and restore

Run the commands on this page in `bash`; other shells, such as fish, may refuse some.

- **When:** every day at 13:15, unless changed in `system/timers/`.
- **Where:** in `backups/` in this folder, and encrypted in the cloud. The cloud
  copy holds the whole folder except `.restic-env`, the keys that unlock it.
- **Kept**, unless changed in `system/settings.conf`: everything for 3 days, then
  14 daily, 8 weekly and 12 monthly. Backups you name yourself
  (`./app backup my-name`) stay until you delete them.
- **Deleted from the cloud by accident:** recoverable only if the bucket keeps old
  versions. On Backblaze the setting is "Keep prior versions for this number of days".
- **Tested:** every Sunday the cloud copy is downloaded and started for real.

## Undo a mistake (the computer still works)

```sh
./app list                # see the backups
./app restore             # load the newest one
./app restore <name>      # or load a specific one
```

All current data is replaced. It is saved first as a backup ending in
`_pre-restore`, so you can go back.

If a restore or update is cut off, for example by a power cut, the app may refuse to
start or back up incomplete data. Follow the steps that `./app status` shows.

If the app is too broken to save first, add `--skip-safety-copy`.

## Start again on a new computer

You need the five values from `.restic-env` that you saved outside the old computer.
Keep a copy of this section with them.

1. Use Linux with systemd and a normal user, not root. Install `restic`, `python3`,
   `curl` and `podman`. Then run `sudo loginctl enable-linger $USER`, so that apps and
   backups run without logging in.
2. Make an empty folder, anywhere, with any name, and go into it.
3. Create `.restic-env` with the five values:
   ```sh
   export RESTIC_REPOSITORY='...'
   export AWS_DEFAULT_REGION='...'
   export AWS_ACCESS_KEY_ID='...'
   export AWS_SECRET_ACCESS_KEY='...'
   export RESTIC_PASSWORD='...'
   ```
4. `chmod 600 .restic-env`
5. `. ./.restic-env` (a dot, a space, then the file)
6. `restic restore latest --target .` brings the whole folder back.
7. Install anything else listed under "Needs" in `README.md`.
8. `./app install` sets up and starts the app, still empty.
9. `./app restore` loads the data.
10. `./app schedule on` turns backups on. Only do this if the old computer no
    longer runs this app.

Then see "Web address" in `README.md` to point the address at the new computer. If
the old computer still works, first run `./app uninstall` there.

## The cloud copy is damaged

If `./app test` says "the cloud backup is damaged", and says so again the next day, start
a new cloud copy. The backups in `backups/` still work, so do not delete them.

1. Create a new, empty bucket and key, and put the new values in `.restic-env`. Save them
   outside this computer too.
2. `( . ./.restic-env; restic init )`
3. `./app backup`, then `./app test`.

Keep the old bucket until the test has passed.

## Get something older from the cloud

```sh
. ./.restic-env
restic snapshots                              # pick an ID by date
restic restore <ID> --target ~/old-copy       # never into this folder
```

Copy the backup you want from `~/old-copy/backups/` into `backups/` here, then run
`./app restore <name>`.
