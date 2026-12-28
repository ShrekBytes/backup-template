# Helpers for ./app.
# Nothing here is specific to one app: app details live in system/app.sh, so
# this file can be copied to other apps unchanged.
# FOLDER is the app folder, wherever it is and whatever it is called.

FOLDER="$(dirname "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")")"
BACKUPS="$FOLDER/backups"     # one sub-folder per backup
STATUS="$FOLDER/.status"      # when each job last succeeded
export PATH="$HOME/.local/bin:$PATH"
umask 077

say()  { printf '%s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

need() {
    local tool
    for tool in "$@"; do
        command -v "$tool" >/dev/null 2>&1 || die "$tool is not installed"
    done
}

confirm() {
    local answer
    read -r -p "$1 Type yes to continue: " answer || true
    [[ "$answer" == yes ]] || die "cancelled, nothing was changed"
}

# Only one backup, test or restore at a time. The lock is file descriptor 9;
# long-running programs are started with 9>&- so they do not keep holding it.
take_lock() {
    mkdir -p "$STATUS" "$BACKUPS"
    exec 9>"$STATUS/lock"
    flock -n 9 && return
    say "Waiting for another job on this app to finish (15 minutes at most)..." >&2
    flock -w 900 9 || die "another job on this app is still running"
}

# Stops an automatic start that is in progress, so that you do not have to wait for
# it. Only for apps that have one; those replace this function in system/app.sh.
app_make_way() { :; }

# An old copy of the folder must not take over the running app.
# INSTALL_LINK, set in system/app.sh, is a link that "./app install" makes.
require_installed_here() {
    local owner
    owner="$(readlink -f "$INSTALL_LINK")"
    [[ ! -e "$INSTALL_LINK" || "$owner" == "$FOLDER"/* ]] ||
        die "$APP_NAME runs from another folder ($owner). Use ./app there."
    [[ ! -L "$INSTALL_LINK" || -e "$INSTALL_LINK" ]] ||
        die "this folder was moved. Run ./app install first, then ./app schedule on"
}

# Without this, stopping would hit another app that has the same name.
require_installed() {   # require_installed [what else to do]
    [[ -e "$INSTALL_LINK" ]] || die "$APP_NAME is not installed from this folder. ${1:-Run ./app install first}"
}

# While a restore or update is replacing the data, this note exists. If the work is
# cut off, the note stays, and nothing starts or backs up half-finished data.
data_unfinished() {   # data_unfinished restore|update [what to do about it]
    write_note unfinished "the last $1 did not finish, so the data is incomplete. ${2:-$(restore_advice)}"
}
restore_advice() {   # RESTORING and NEW_BACKUP are set by cmd_restore
    say "Run: ./app restore ${RESTORING:-}"
    if [[ -n "${NEW_BACKUP:-}" ]]; then
        say "The data from before that restore is in backups/$NEW_BACKUP"
    else
        grep -s '^The data from before' "$STATUS/unfinished"   # a second try was cut off too
    fi
}
write_note() {   # write_note <file in .status> <text>; sync: really on disk, in case the power fails
    printf '%s\n' "$2" > "$STATUS/$1" && sync || die "could not write to .status/"
}
data_complete() { sync; rm -f -- "$STATUS/unfinished"; }   # sync: really on disk, in case the power fails
require_complete_data() {
    [[ ! -e "$STATUS/unfinished" ]] || die "$(cat "$STATUS/unfinished")"
}

# While an update is not known to work, this note holds the steps to go back. After a
# failed update, a next try keeps the first note, which names the last good version.
update_started() {   # update_started <steps>; sets GO_BACK to the steps that count
    [[ -s "$STATUS/update-unfinished" ]] || write_note update-unfinished "$1"
    GO_BACK="$(cat "$STATUS/update-unfinished")"
}
update_finished() { rm -f -- "$STATUS/update-unfinished"; }

# If the app works again, going back would only lose newer data. It must also run the
# version that is set now, not one from before or after a half-done update.
check_update() {
    [[ -e "$STATUS/update-unfinished" ]] || return 0
    ! { app_is_running && app_is_current; } || update_finished
}

# The same, but not while another job is busy.
forget_solved_update() {
    [[ -e "$STATUS/update-unfinished" && ! -e "$STATUS/unfinished" ]] || return 0
    (exec 9>"$STATUS/lock"; flock -n 9 && check_update)
    return 0
}

runs_image() {   # runs_image <container> <image>; compares IDs, as names can differ
    local id
    id="$(podman image inspect --format '{{.Id}}' "$2" 2>/dev/null)"
    [[ -n "$id" && "$(podman inspect --format '{{.Image}}' "$1" 2>/dev/null)" == "$id" ]]
}

# A bad version can answer for a moment and then crash, again and again.
stays_up() {   # stays_up <container>
    local format='{{.Id}} {{.State.StartedAt}} {{.State.Running}}' before
    before="$(podman inspect --format "$format" "$1" 2>/dev/null)"
    sleep 10
    [[ "$before" == *true && "$(podman inspect --format "$format" "$1" 2>/dev/null)" == "$before" ]] && app_is_running
}

# Just after the computer starts, give the app up to 5 minutes to start as well.
wait_after_boot() {
    local _
    (( $(cut -d. -f1 /proc/uptime) < 900 )) || return 0
    for _ in $(seq 1 30); do app_is_running && return 0; sleep 10; done
    return 0
}

mark_done() { date '+%F %H:%M' > "$STATUS/$1"; }
last_done() { cat "$STATUS/$1" 2>/dev/null || echo never; }

# ---- Local backups --------------------------------------------------------
# Each backup is a folder: backups/2026-12-26_13-15-00 or, with a label,
# backups/2026-12-26_13-15-00_pre-update. A backup is built in a hidden
# folder and renamed only once it is verified, so a visible one is complete.

BACKUP_NAME='^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}(_[a-z0-9-]+)?$'

list_backups() {   # newest first
    local path
    for path in "$BACKUPS"/*/; do
        path="${path%/}"
        [[ "${path##*/}" =~ $BACKUP_NAME ]] && printf '%s\n' "${path##*/}"
    done | sort -r
}

check_files() { (cd "$1" && sha256sum --check --quiet SHA256SUMS); }

# Reads the whole tar file, and checks every SQLite database inside it, except those
# listed in SKIP_CHECK in settings.conf.
check_tar() {   # check_tar <file>; prints a description in a few words
    # Not in /tmp, which is often in memory and too small for a large database.
    TMPDIR="$STATUS" SKIP_CHECK="${SKIP_CHECK:-}" python3 - "$@" <<'PY'
import fnmatch, os, shutil, sqlite3, sys, tarfile, tempfile

def check(path):
    try:
        db = sqlite3.connect(path)
        try:
            return db.execute("PRAGMA integrity_check").fetchone()[0]
        finally:
            db.close()
    except sqlite3.Error as error:
        # It needs an add-on that only the app has, so it cannot be checked here.
        return "skipped" if str(error).startswith(("no such", "unknown tokenizer")) else str(error)

files = databases = 0
skip = os.environ["SKIP_CHECK"].split()
try:
    with tarfile.open(sys.argv[1]) as tar:
        members = {m.name: m for m in tar if m.isfile()}
        for name, member in members.items():
            files += 1
            if tar.extractfile(member).read(16) != b"SQLite format 3\0":
                continue
            if any(fnmatch.fnmatch(name.removeprefix("./"), pattern) for pattern in skip):
                continue
            with tempfile.TemporaryDirectory(prefix="download-") as folder:
                for end in ("", "-wal", "-journal"):   # these hold unfinished changes
                    if name + end in members:
                        with open(os.path.join(folder, "db" + end), "wb") as copy:
                            shutil.copyfileobj(tar.extractfile(members[name + end]), copy)
                result = check(os.path.join(folder, "db"))
            if result not in ("ok", "skipped"):
                sys.exit(f"database {name.removeprefix('./')} is damaged: {result}\n"
                         "If the app does not need it, add it to SKIP_CHECK in system/settings.conf.")
            databases += result == "ok"
except (OSError, EOFError, tarfile.TarError) as error:
    sys.exit(f"cannot read the backup: {error!r}")
if not files:
    sys.exit("the backup contains no files (is the app still empty?)")
print(f"{files} files, {databases} SQLite databases checked")
PY
}

check_label() {
    [[ -z "$1" || "$1" =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "a name may only use a-z, 0-9 and -"
    [[ "$1" != pre-update && "$1" != pre-restore ]] || die "$1 is for automatic copies, which are deleted later"
}

make_local_backup() {   # make_local_backup [label]; sets NEW_BACKUP
    local label="${1:-}" work summary free_mb
    rm -rf -- "${BACKUPS:?}"/.unfinished-*   # first, as one may have filled the disk
    free_mb=$(df -Pk "$BACKUPS" | awk 'NR == 2 { print int($4 / 1024) }')
    (( free_mb >= MIN_FREE_MB )) || die "only ${free_mb} MB of disk space left"

    NEW_BACKUP="$(date +%F_%H-%M-%S)${label:+_$label}"
    work="$BACKUPS/.unfinished-$NEW_BACKUP"
    mkdir "$work" || die "cannot create $work"

    app_dump "$work" || { rm -rf -- "$work"; die "could not copy the data out of $APP_NAME"; }
    summary=$(app_verify "$work") || { rm -rf -- "$work"; die "the new backup failed verification"; }
    {
        say "App:      $APP_NAME"
        say "Created:  $(date '+%F %H:%M:%S %Z')"
        say "Version:  $(app_version)"
        say "Contents: $summary"
    } > "$work/info.txt"
    (cd "$work" && sha256sum -- * > SHA256SUMS) || die "could not write checksums"
    sync   # really on disk, in case the power fails
    mv -- "$work" "$BACKUPS/$NEW_BACKUP" || die "could not finish the backup"
    say "Local backup OK: backups/$NEW_BACKUP ($summary)"
}

# Same rule as the cloud copy, plus the newest KEEP_SAFETY_COPIES automatic
# safety copies. Backups you named yourself are never removed.
prune_local_backups() {
    local name day week month recent keep newest=1 safety=0 days=0 weeks=0 months=0
    local -A seen=()
    recent=$(date -d "$KEEP_ALL_DAYS days ago" +%F_%H-%M-%S)
    while IFS= read -r name; do
        keep=$newest; newest=0
        day=${name:0:10}; month=${name:0:7}; week=$(date -d "$day" +%G-W%V)
        [[ "$name" > "$recent" ]] && keep=1
        case "${name:20}" in   # the label
            '') ;;
            pre-update|pre-restore)
                if (( safety < KEEP_SAFETY_COPIES )); then keep=1; safety=$((safety + 1)); fi ;;
            *) keep=1 ;;
        esac
        if [[ -z "${seen[$day]:-}" ]] && (( days < KEEP_DAILY )); then
            keep=1; days=$((days + 1)); seen[$day]=1
        fi
        if [[ -z "${seen[$week]:-}" ]] && (( weeks < KEEP_WEEKLY )); then
            keep=1; weeks=$((weeks + 1)); seen[$week]=1
        fi
        if [[ -z "${seen[$month]:-}" ]] && (( months < KEEP_MONTHLY )); then
            keep=1; months=$((months + 1)); seen[$month]=1
        fi
        (( keep )) && continue
        say "Removing old local backup: $name"
        rm -rf -- "${BACKUPS:?}/$name"
    done < <(list_backups)
}

# ---- Cloud copy (restic) --------------------------------------------------

cloud_ready() { [[ -f "$FOLDER/.restic-env" ]]; }

load_cloud_settings() {
    need restic
    cloud_ready || die "no .restic-env file (see RESTORE.md)"
    chmod 600 "$FOLDER/.restic-env"
    # shellcheck disable=SC1091
    . "$FOLDER/.restic-env"
    [[ -n "${RESTIC_REPOSITORY:-}" && -n "${RESTIC_PASSWORD:-}" ]] \
        || die ".restic-env must set RESTIC_REPOSITORY and RESTIC_PASSWORD"
}

# A power cut during an upload leaves a lock that blocks later work. This only
# removes locks whose owner is gone.
clear_old_locks() { restic unlock --quiet >/dev/null || die "cannot reach the cloud backup"; }

# The whole folder is uploaded, except the keys that unlock the upload itself.
upload_to_cloud() {
    local folder
    folder="$(sed 's/[][*?\\]/\\&/g' <<<"$FOLDER")"   # restic reads these characters as patterns
    load_cloud_settings
    clear_old_locks
    (cd "$FOLDER" && restic backup --quiet --tag "$CLOUD_TAG" \
        --exclude "$folder/.restic-env" --exclude "$folder/.status" \
        --exclude "$folder/backups/.unfinished-*" .) || die "cloud upload failed"
    restic forget --quiet --tag "$CLOUD_TAG" --group-by '' --prune \
        --keep-within "${KEEP_ALL_DAYS}d" --keep-daily "$KEEP_DAILY" \
        --keep-weekly "$KEEP_WEEKLY" --keep-monthly "$KEEP_MONTHLY" \
        || die "uploaded, but could not remove old cloud copies"
    say "Cloud backup OK: $RESTIC_REPOSITORY"
}

last_cloud_computer() {
    restic snapshots --no-lock --json --tag "$CLOUD_TAG" latest 2>/dev/null |
        python3 -c 'import json, sys; print((json.load(sys.stdin) or [{}])[-1].get("hostname", ""))' 2>/dev/null
}

# ---- Links ----------------------------------------------------------------
# systemd and Podman look in fixed places, so those get symlinks to this folder.

TIMER_DIR="$HOME/.config/systemd/user"

# link <where the link goes> <file or folder it points to>
# Refuses to take over a link that belongs to another copy of the app, unless
# that copy is gone (for example because the folder was moved).
link() {
    local link="$1" target="$2" current
    current="$(readlink -f "$link")"
    if [[ -L "$link" && -e "$link" && "$current" != "$FOLDER"/* ]]; then
        die "$link belongs to $current. Run ./app uninstall there first."
    fi
    [[ -L "$link" || ! -e "$link" ]] || die "$link exists and is not a symlink"
    mkdir -p "$(dirname "$link")"
    ln -sfn "$target" "$link"
}

turn_off() {   # turn_off <name>.timer; does nothing for other files
    [[ "$1" == *.timer && -L "$TIMER_DIR/timers.target.wants/$1" ]] || return 0
    [[ ! -e "$TIMER_DIR/$1" || "$(readlink -f "$TIMER_DIR/$1")" == "$FOLDER"/* ]] ||
        die "$1 belongs to another folder ($(readlink -f "$TIMER_DIR/$1"))"
    systemctl --user stop "$1"
    systemctl --user disable --quiet "$1"
    systemctl --user reset-failed "$1" 2>/dev/null
    return 0
}

# ---- Container files ------------------------------------------------------

# unit_value <setting> <file>; Podman ignores spaces at the end of a line, so this does too.
unit_value() { sed -n "s/[[:space:]]*\$//; s/^$1=//p" "$2"; }

# Backups copy the volume in system/container/*.volume, so the app must use that one.
require_own_volume() {   # require_own_volume <app folder>
    local file
    file="$(ls "$1"/system/container/*.volume)"
    [[ "$(unit_value Volume "$1"/system/container/*.container)" == "${file##*/}:"* ]] ||
        die "Volume= in the .container file must start with ${file##*/}: or the wrong data is backed up"
}

# A test must start the app the way it really runs. So it stops on any container setting
# that is not harmless, not used by app_try, and not named here.
require_known_settings() {   # require_known_settings <app folder> [setting that app_try uses]...
    local folder="$1" names='ContainerName|Image|PublishPort|LogDriver|StopTimeout|Health[A-Za-z]*' lines extra
    shift
    (( $# == 0 )) || names+="$(printf '|%s' "$@")"
    ! compgen -G "$folder/system/container/*.d" >/dev/null ||
        die "the test does not read the extra files in system/container/*.d. Put their settings in the .container file"
    lines="$(awk '/^[[:space:]]*\[(Unit|Container|Service|Install|Quadlet)\]/ { on = /\[Container\]/; next } on { sub(/[[:space:]]+$/, ""); print }' \
        "$folder"/system/container/*.container)"
    extra="$(grep -vE "^(\$|[#;]|EnvironmentFile=\.\./\.\./\.env\$|Volume=[^:]*:[^:]*\$|($names)=)" <<<"$lines")"
    (( $? < 2 )) || die "could not check the settings in system/container/"
    [[ -z "$extra" ]] || die "app_try in system/app.sh does not use these settings yet: $extra"
    [[ "$(grep -c '^Volume=' <<<"$lines")" == 1 ]] || die "app_try in system/app.sh handles exactly one volume"
    require_own_volume "$folder"
}

# ---- Tests ----------------------------------------------------------------

# app_try puts this label on every container, pod and volume it makes. The label,
# not the name, decides what is removed, so a real app can never match.
TEST_LABEL="app-test=$FOLDER"

remove_test_copies() {   # also those left behind by a test that was cut off
    local filter="label=$TEST_LABEL"
    {
        podman ps -aq --filter "$filter" | xargs -r podman rm -f -v -t 0
        podman pod ls -q --filter "$filter" | xargs -r podman pod rm -f -t 0
        podman volume ls -q --filter "$filter" | xargs -r podman volume rm -f
    } >/dev/null 2>&1
    return 0
}

# ---- Alerts ---------------------------------------------------------------
# ALERT_URL is a Healthchecks.io-style address: a plain visit means success,
# /fail means failure, and silence for too long also raises an alert.

# Prints what is wrong, or nothing. A good backup alone is not enough to say OK.
find_problem() {   # find_problem [how often to ask the app]
    local try
    [[ ! -e "$STATUS/test-failed" ]] || { say "the last backup test failed (run: ./app test)"; return; }
    if [[ -e "$STATUS/schedule-on" && -z "$(find "$STATUS/schedule-on" "$STATUS/test-$TEST_SOURCE" -mtime -9 2>/dev/null)" ]]; then
        say "the weekly backup test has not succeeded for 9 days (run: ./app test)"; return
    fi
    for try in $(seq 1 "${1:-1}"); do
        app_is_running && return
        (( try == ${1:-1} )) || sleep 10
    done
    if [[ -e "$INSTALL_LINK" ]]; then
        say "$APP_NAME is not running (run: ./app start)"
    else
        say "$APP_NAME is not installed (run: ./app install)"
    fi
}

send_alert() {   # send_alert ok|fail
    local url="$ALERT_URL"
    [[ -n "$url" ]] || return 0
    [[ "$1" == ok ]] || url="$url/fail"
    curl -fsS --max-time 10 --retry 2 -o /dev/null "$url" || warn "could not reach the alert service"
}

CLOUD_BACKUP=yes   # unless settings.conf says otherwise
# shellcheck disable=SC1091
. "$FOLDER/system/settings.conf"
[[ "$CLOUD_BACKUP" == no ]] && TEST_SOURCE=local || TEST_SOURCE=cloud   # what the weekly test uses
# shellcheck disable=SC1091
. "$FOLDER/system/app.sh"
