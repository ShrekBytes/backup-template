# Everything the scripts need to know about My App, and the only script that
# differs between apps. ./app calls these functions:
#
#   app_install      set the app up from this folder and start it
#   app_uninstall    stop it and undo app_install, keeping the data
#   app_version      print the installed version
#   app_start        start it and wait until it answers
#   app_stop         stop it
#   app_is_running   is it up and answering?
#   app_is_current   does it run the version that is set now, and stay up?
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
APP_NEEDS=(podman systemctl python3 curl nsenter tar)   # programs that must be installed
CHECK_PATH="/"                            # a page that works when the app is healthy
DATA_FILE="data.tar"

# Names come from the files in system/container/, so they are written down only once.
UNIT_FILE="$(ls "$FOLDER"/system/container/*.container)"
SERVICE="$(basename "$UNIT_FILE" .container).service"
CONTAINER="$(unit_value ContainerName "$UNIT_FILE")"
VOLUME="$(unit_value VolumeName "$FOLDER"/system/container/*.volume)"
DATA_PATH="$(unit_value Volume "$UNIT_FILE" | cut -d: -f2 | head -1)"
APP_PORT="$(sed -n 's/^PublishPort=.*:\([0-9]*\).*/\1/p' "$UNIT_FILE" | head -1)"

INSTALL_LINK="$HOME/.config/containers/systemd/${SERVICE%.service}"

image_of()    { unit_value Image "$1"/system/container/*.container; }
app_version() { image_of "$FOLDER" | sed 's/@.*//; s/.*://'; }

# ---- Running --------------------------------------------------------------

app_install() {
    [[ -f "$FOLDER/.env" ]] || die "no .env file in this folder"
    chmod 600 "$FOLDER/.env"
    # Linking the folder, not the files, is what lets Podman find ../../.env.
    link "$INSTALL_LINK" "$FOLDER/system/container"
    download_image
    app_start
}

# Before starting, because systemd stops a start that takes too long.
download_image() {
    podman image exists "$(image_of "$FOLDER")" || podman pull "$(image_of "$FOLDER")" >/dev/null ||
        die "could not download $(image_of "$FOLDER")"
}

app_uninstall() {
    systemctl --user stop "$SERVICE" 2>/dev/null
    rm -f -- "$INSTALL_LINK"
    say "The data is still in the Podman volume $VOLUME."
}

app_start() {
    systemctl --user daemon-reload   # picks up changes in system/container/
    systemctl --user cat "$SERVICE" >/dev/null 2>&1 ||
        die "Podman cannot use system/container/. Check it for typing mistakes, then run: ./app install"
    systemctl --user start "$SERVICE" 9>&- && wait_until_answering ||
        die "$APP_NAME did not start: journalctl --user -u $SERVICE -n 50"
}

app_stop() { systemctl --user stop "$SERVICE"; }

app_is_running() { is_answering "$CONTAINER"; }

app_is_current() { runs_image "$CONTAINER" "$(image_of "$FOLDER")" && stays_up "$CONTAINER"; }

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
    local end=$((SECONDS + 90))
    while (( SECONDS < end )); do
        is_answering "${1:-$CONTAINER}" && return 0
        sleep 1
    done
    return 1
}

# ---- Backups --------------------------------------------------------------

# Copy the live data into folder $1. The app is started again even if this is cut
# off; if that is impossible, the note "paused" makes the next backup start it. The copy
# still counts then, so a broken app can be saved before a restore.
app_dump() (
    require_own_volume "$FOLDER"
    case "$(systemctl --user is-active "$SERVICE")" in
        inactive|failed) [[ -e "$STATUS/paused" ]] || resume=no ;;   # stopped on purpose
    esac
    if [[ "${resume:-yes}" == yes ]]; then
        touch "$STATUS/paused"
        trap 'rc=$?; trap - EXIT; trap "" INT TERM HUP; (app_start) && rm -f -- "$STATUS/paused"; exit "$rc"' EXIT
        trap 'exit 1' INT TERM HUP
    fi
    # Also when it is not installed: then there is nothing to stop, but still data to save.
    app_stop 2>/dev/null || [[ "$(podman inspect --format '{{.State.Running}}' "$CONTAINER" 2>/dev/null)" != true ]] ||
        die "could not stop $APP_NAME"
    # Not "podman volume export": it leaves out who owns the top folder, and then
    # apps that run as their own user cannot save anything after a restore.
    podman unshare tar -c --numeric-owner -C "$(volume_path "$VOLUME")" -f - . > "$1/$DATA_FILE"
)

volume_path() { podman volume inspect --format '{{.Mountpoint}}' "$1"; }

app_verify() { check_tar "$1/$DATA_FILE"; }

# Is there anything worth saving? Any file at all counts. If Podman cannot
# tell, this says "not empty", so a restore never skips the safety copy by mistake.
app_is_empty() {
    local path file
    podman volume exists "$VOLUME"
    case $? in 0) ;; 1) return 0 ;; *) return 1 ;; esac   # 1 means there is no volume
    path="$(volume_path "$VOLUME")" || return 1
    file="$(podman unshare find "$path" -type f -print -quit)" || return 1
    [[ -z "$file" ]]
}

fill_volume() {   # fill_volume <volume> <folder with a backup>
    podman unshare tar -x -p --numeric-owner -C "$(volume_path "$1")" -f - < "$2/$DATA_FILE"
}

app_load() {     # replace the live data with the backup in folder $1
    data_unfinished restore
    app_stop 2>/dev/null
    # Unlinked while loading, so a power cut cannot start it with half its data.
    rm -f -- "$INSTALL_LINK"
    systemctl --user daemon-reload
    podman volume rm --force "$VOLUME" >/dev/null
    podman volume create "$VOLUME" >/dev/null && fill_volume "$VOLUME" "$1" ||
        die "loading the backup failed and $APP_NAME is stopped. Try: ./app restore ${1##*/}"
    data_complete
    rm -f -- "$STATUS/paused"
    app_install
}

# Load backup $1 into a throwaway copy of the app described by folder $2, and
# check that it really starts. The copy has no network and is always deleted.
# It uses only the image, .env and one data volume, and stops if the .container file
# has other settings that matter. Then add what the setting does to "podman run", and its
# name to require_known_settings.
app_try() {
    local name="$CONTAINER-test-$$" rc=1
    require_known_settings "$2"   # add the names of settings you add below, such as: "$2" User Exec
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
    local version="${1:-}" image digest old_image
    [[ "$version" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "usage: ./app update <version>"
    old_image="$(image_of "$FOLDER")"
    image="${old_image%@*}"; image="${image%:*}:$version"

    say "Downloading $version..."
    podman pull --quiet "$image" >/dev/null || die "could not download $image"
    digest="$(podman image inspect --format '{{index .RepoDigests 0}}' "$image" | sed 's/.*@//')"
    [[ "$digest" == sha256:* ]] || die "could not read the image digest"

    do_backup pre-update   # stops here if it fails
    update_started "Go back to the previous version:
  1. In system/container/$(basename "$UNIT_FILE"), set: Image=$old_image
  2. ./app restore $NEW_BACKUP"

    # Stopped first: if this is cut off, the old version must not look like the new one.
    app_stop || die "could not stop $APP_NAME, so it was not updated"
    # The digest pins the exact build, so it cannot change by itself.
    sed -i "s|^Image=.*|Image=$image@$digest|" "$UNIT_FILE"
    systemctl --user daemon-reload
    systemctl --user start "$SERVICE" 9>&-
    if wait_until_answering && stays_up "$CONTAINER"; then
        update_finished
        say "$APP_NAME $version is running."
        return 0
    fi

    cat >&2 <<TEXT
ERROR: $APP_NAME $version did not start properly.
Logs: journalctl --user -u $SERVICE -n 100

Try ./app start first. If that does not help:
$GO_BACK
TEXT
    exit 1
}
