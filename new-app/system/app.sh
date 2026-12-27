# Everything the scripts need to know about My App, and the only script that
# differs between apps. ./app calls these functions:
#
#   app_install      set the app up from this folder and start it
#   app_uninstall    stop it and undo app_install, keeping the data
#   app_version      print the installed version
#   app_start        start it and wait until it answers
#   app_stop         stop it
#   app_is_running   is it up and answering?
#   app_update VER   back up, then move to version VER
#   app_dump DIR     copy all live data into DIR
#   app_verify DIR   check that copy and describe it in a few words
#   app_is_empty     is this a fresh install with nothing worth saving?
#   app_load DIR     replace the live data with that copy
#   app_try DIR FOLDER   start a throwaway app from that copy, then delete it
#
# This version suits an app with ONE container that keeps ALL its data in ONE
# volume. The app stops for a few seconds during each backup, so the copy is
# always consistent. Change it if the app needs something else.

APP_NAME="My App"
CLOUD_TAG="myapp"
APP_NEEDS=(podman python3 curl nsenter tar)   # programs that must be installed
CHECK_PATH="/"                            # a page that works when the app is healthy
DATA_FILE="data.tar"

# Names come from the files in system/container/, so they are written down only once.
UNIT_FILE="$(ls "$FOLDER"/system/container/*.container)"
SERVICE="$(basename "$UNIT_FILE" .container).service"
CONTAINER="$(sed -n 's/^ContainerName=//p' "$UNIT_FILE")"
VOLUME="$(sed -n 's/^VolumeName=//p' "$FOLDER"/system/container/*.volume)"
DATA_PATH="$(sed -n 's/^Volume=[^:]*:\([^:]*\).*/\1/p' "$UNIT_FILE" | head -1)"
APP_PORT="$(sed -n 's/^PublishPort=.*:\([0-9]*\).*/\1/p' "$UNIT_FILE" | head -1)"

PODMAN_LINK="$HOME/.config/containers/systemd/${SERVICE%.service}"
INSTALL_LINK="$PODMAN_LINK"

image_of()    { sed -n 's/^Image=//p' "$1"/system/container/*.container; }
app_version() { image_of "$FOLDER" | sed 's/@.*//; s/.*://'; }

# ---- Running --------------------------------------------------------------

app_install() {
    [[ -f "$FOLDER/.env" ]] || die "no .env file in this folder"
    chmod 600 "$FOLDER/.env"
    # Linking the folder, not the files, is what lets Podman find ../../.env.
    link "$PODMAN_LINK" "$FOLDER/system/container"
    systemctl --user daemon-reload
    app_start
}

app_uninstall() {
    [[ "$(readlink -f "$PODMAN_LINK")" == "$FOLDER/system/container" ]] ||
        die "$APP_NAME is not installed from this folder"
    systemctl --user stop "$SERVICE"
    rm -f -- "$PODMAN_LINK"
    say "The data is still in the Podman volume $VOLUME."
}

app_start() {
    systemctl --user start "$SERVICE" 9>&- && wait_until_answering ||
        die "$APP_NAME did not start: journalctl --user -u $SERVICE -n 50"
}

app_stop() { systemctl --user stop "$SERVICE"; }

app_is_running() { is_answering "$CONTAINER"; }

# Asks from inside the container's own network, so it also works for the
# throwaway copy in app_try, which has no connection to the outside.
is_answering() {
    local pid
    pid="$(podman inspect --format '{{.State.Pid}}' "$1" 2>/dev/null)"
    [[ "${pid:-0}" != 0 ]] || return 1
    podman unshare nsenter -t "$pid" -n \
        curl -fsS -m 5 -o /dev/null "http://127.0.0.1:$APP_PORT$CHECK_PATH" 2>/dev/null
}

wait_until_answering() {   # wait_until_answering [container]
    local _
    for _ in $(seq 1 90); do
        is_answering "${1:-$CONTAINER}" && return 0
        sleep 1
    done
    return 1
}

# ---- Backups --------------------------------------------------------------

# Copy the live data into folder $1. The app is started again even if this is cut
# off; if that is impossible, the note "paused" makes the next backup start it.
app_dump() (
    case "$(systemctl --user is-active "$SERVICE")" in
        inactive|failed) [[ -e "$STATUS/paused" ]] || resume=no ;;   # stopped on purpose
    esac
    if [[ "${resume:-yes}" == yes ]]; then
        touch "$STATUS/paused"
        trap 'rc=$?; trap - EXIT; app_start; rm -f -- "$STATUS/paused"; exit "$rc"' EXIT
        trap 'exit 1' INT TERM HUP
    fi
    app_stop || exit 1
    # Not "podman volume export": it leaves out who owns the top folder, and then
    # apps that run as their own user cannot save anything after a restore.
    podman unshare tar -c --numeric-owner -C "$(volume_path "$VOLUME")" -f - . > "$1/$DATA_FILE"
)

volume_path() { podman volume inspect --format '{{.Mountpoint}}' "$1"; }

app_verify() {   # check the data in folder $1 and describe it in a few words
    python3 - "$1/$DATA_FILE" <<'PY'
import os, shutil, sqlite3, sys, tarfile, tempfile

files = databases = 0
try:
    with tarfile.open(sys.argv[1]) as tar:
        members = {m.name: m for m in tar if m.isfile()}
        for name, member in members.items():
            files += 1
            if tar.extractfile(member).read(16) != b"SQLite format 3\0":
                continue
            with tempfile.TemporaryDirectory() as folder:
                for end in ("", "-wal"):   # -wal holds the newest changes
                    if name + end in members:
                        with open(os.path.join(folder, "db" + end), "wb") as copy:
                            shutil.copyfileobj(tar.extractfile(members[name + end]), copy)
                db = sqlite3.connect(os.path.join(folder, "db"))
                result = db.execute("PRAGMA integrity_check").fetchone()[0]
                db.close()
            if result != "ok":
                sys.exit(f"database {name} is damaged: {result}")
            databases += 1
except (OSError, EOFError, tarfile.TarError, sqlite3.Error) as error:
    sys.exit(f"cannot read the backup: {error!r}")
if not files:
    sys.exit("the backup contains no files (is the app still empty?)")
print(f"{files} files, {databases} SQLite databases checked")
PY
}

# Is there anything worth saving? Any file at all counts.
app_is_empty() {
    local path
    podman volume exists "$VOLUME" || return 0
    path="$(volume_path "$VOLUME")" && [[ -z "$(podman unshare find "$path" -type f -print -quit)" ]]
}

fill_volume() {   # fill_volume <volume> <folder with a backup>
    podman unshare tar -x -p --numeric-owner -C "$(volume_path "$1")" -f - < "$2/$DATA_FILE"
}

app_load() {     # replace the live data with the backup in folder $1
    data_unfinished restore
    app_stop 2>/dev/null
    # Unlinked while loading, so a power cut cannot start it with half its data.
    rm -f -- "$PODMAN_LINK"
    systemctl --user daemon-reload
    podman volume rm --force "$VOLUME" >/dev/null
    podman volume create "$VOLUME" >/dev/null && fill_volume "$VOLUME" "$1" ||
        die "loading the backup failed and $APP_NAME is stopped. Try: ./app restore"
    data_complete
    rm -f -- "$STATUS/paused"
    app_install
}

# Load backup $1 into a throwaway copy of the app described by folder $2, and
# check that it really starts. The copy has no network and is always deleted.
# It knows only the image, .env and one data volume. Anything else that the app
# needs from the .container file must be added here too.
app_try() {
    local name="$CONTAINER-test-$$" rc=1 extra
    extra="$(sed '/^\[Service\]/,$d' "$2"/system/container/*.container |
        grep -E '^(Entrypoint|Environment|Exec|Group|Mount|PodmanArgs|Secret|Tmpfs|User|UserNS)=')"
    [[ -z "$extra" ]] || die "app_try in system/app.sh does not use these settings yet: $extra"
    [[ "$(grep -c '^Volume=' "$2"/system/container/*.container)" == 1 ]] ||
        die "app_try in system/app.sh handles exactly one volume"
    remove_test_copies
    if podman volume create --label "$TEST_LABEL" "$name" >/dev/null && fill_volume "$name" "$1" &&
        podman run -d --name "$name" --label "$TEST_LABEL" --network none --env-file "$2/.env" \
            -v "$name:$DATA_PATH" "$(image_of "$2")" >/dev/null 9>&-; then
        wait_until_answering "$name" && rc=0
    fi
    (( rc == 0 )) || podman logs --tail 20 "$name" >&2 || true
    remove_test_copies
    return "$rc"
}

# ---- Updating -------------------------------------------------------------

app_update() {
    local version="${1:-}" image digest old_image before
    [[ "$version" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "usage: ./app update <version>"
    old_image="$(image_of "$FOLDER")"
    image="${old_image%@*}"; image="${image%:*}:$version"

    say "Downloading $version..."
    podman pull --quiet "$image" >/dev/null || die "could not download $image"
    digest="$(podman image inspect --format '{{index .RepoDigests 0}}' "$image" | sed 's/.*@//')"
    [[ "$digest" == sha256:* ]] || die "could not read the image digest"

    do_backup pre-update   # stops here if it fails
    before="$NEW_BACKUP"

    # The digest pins the exact build, so it cannot change by itself.
    sed -i "s|^Image=.*|Image=$image@$digest|" "$UNIT_FILE"
    systemctl --user daemon-reload
    systemctl --user restart "$SERVICE" 9>&-
    if wait_until_answering; then
        say "$APP_NAME $version is running."
        return 0
    fi

    cat >&2 <<TEXT
ERROR: $APP_NAME $version did not start properly.
Logs: journalctl --user -u $SERVICE -n 100

To go back to the previous version:
  1. In system/container/$(basename "$UNIT_FILE"), set: Image=$old_image
  2. systemctl --user daemon-reload
  3. ./app restore --skip-safety-copy $before
TEXT
    exit 1
}
