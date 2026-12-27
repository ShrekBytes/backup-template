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
# This version suits a Docker Compose app with any number of containers that keep ALL
# their data in the volumes listed in compose.yaml. All containers stop during each
# backup, so the copy is always consistent, also for databases.

APP_NAME="My App"
CLOUD_TAG="myapp"
APP_NEEDS=(docker python3 curl)           # programs that must be installed
WEB_SERVICE="app"                         # the service in compose.yaml that answers
CHECK_PATH="/"                            # a page that works when the app is healthy
HELPER="docker.io/library/busybox:1.37.0" # small image that copies data in and out

# Names come from compose.yaml, so they are written down only once.
COMPOSE_FILE_PATH="$FOLDER/system/container/compose.yaml"
PROJECT="$(sed -n 's/^name: *//p' "$COMPOSE_FILE_PATH")"
INSTALL_LINK="$HOME/.config/docker-apps/$PROJECT"   # shows which folder runs the app

compose() { compose_in "$FOLDER" "$@"; }
compose_in() {   # compose_in <app folder> <arguments>
    # Errors only: Compose warns about every $ sign in .env, each time. The backup's own
    # cloud keys must not replace settings of the app that have the same name.
    env -u AWS_ACCESS_KEY_ID -u AWS_SECRET_ACCESS_KEY -u AWS_DEFAULT_REGION \
        docker --log-level error compose --progress quiet -p "$PROJECT" --env-file "$1/.env" -f "$1/system/container/compose.yaml" "${@:2}"
}

# Answers questions about compose.yaml. The output of "test" contains passwords.
#   web             the image and port of WEB_SERVICE
#   volumes         one line per volume: its name in compose.yaml and in Docker
#   check           stop with a message if a backup would miss something
#   test NAME       compose.yaml for a throwaway copy called NAME
stack() {   # stack <question> [app folder] [name]
    local config
    config="$(compose_in "${2:-$FOLDER}" config --format json)" || return 1
    python3 -c "$STACK_PY" "$1" "$WEB_SERVICE" "$TEST_LABEL" "${3:-}" <<<"$config"
}

STACK_PY='
import json, sys

question, web, label, name = sys.argv[1:]
config = json.load(sys.stdin)
services, volumes = config["services"], config.get("volumes") or {}
stop = lambda text: sys.exit(f"ERROR: compose.yaml: {text}")

if web not in services or not services[web].get("ports"):
    stop(f"the service {web} (WEB_SERVICE in system/app.sh) does not exist or has no ports")
if not services[web].get("image"):
    stop(f"the service {web} needs an image from a registry, not build")

if question == "web":
    print(services[web]["image"], services[web]["ports"][0]["target"])

elif question == "volumes":
    for key, volume in volumes.items():
        print(key, volume["name"])

elif question == "check":
    if not volumes:
        stop("there are no volumes, so there is nothing to back up")
    for key, volume in volumes.items():
        if volume.get("external"):
            stop(f"the volume {key} is external; list it as a normal volume")
    for key, service in services.items():
        if service.get("network_mode") == "host":
            stop(f"{key} uses the network of the computer; use ports instead")
        for mount in service.get("volumes") or []:
            where = mount["target"]
            if mount["type"] == "bind" and not mount.get("read_only"):
                stop(f"{key} can write to a normal folder at {where}, which is not backed up. "
                     "Use a volume, or add :ro if the app only reads it")
            if mount["type"] == "volume" and not mount.get("source"):
                stop(f"{key} has a volume without a name at {where}, which is not backed up")

elif question == "test":   # no ports, no way out, and nothing shared with the real app
    key, value = label.replace("$", "$$").split("=", 1)
    config["name"] = name
    networks = config.get("networks") or {}
    config["networks"] = {n: {"internal": True, "labels": {key: value}} for n in networks}
    config["volumes"] = {v: {"name": f"{name}_{v}"} for v in volumes}
    for service in services.values():
        for setting in ("ports", "container_name"):
            service.pop(setting, None)
        service["restart"] = "no"
        service["labels"] = {**(service.get("labels") or {}), key: value}
        for network in (service.get("networks") or {}).values():
            for setting in ("ipv4_address", "ipv6_address", "mac_address"):
                (network or {}).pop(setting, None)
    print(json.dumps(config))
'

app_version() {
    local image port
    read -r image port <<<"$(stack web)"
    image="${image%@*}"
    say "${image##*:}"
}

# ---- Running --------------------------------------------------------------

app_install() {
    [[ -f "$FOLDER/.env" ]] || die "no .env file in this folder"
    chmod 600 "$FOLDER/.env"
    docker info >/dev/null 2>&1 ||
        die "cannot use Docker. Is it running, and is $USER in the docker group? (docker info shows more)"
    stack check || exit 1
    link "$INSTALL_LINK" "$FOLDER/system/container"
    app_start
    warn_unnamed_volumes
}

app_uninstall() {
    [[ "$(readlink -f "$INSTALL_LINK")" == "$FOLDER/system/container" ]] ||
        die "$APP_NAME is not installed from this folder"
    compose down || die "could not stop $APP_NAME"
    rm -f -- "$INSTALL_LINK"
    say "The data is still in Docker volumes: $(volumes | cut -d' ' -f2 | xargs)"
}

app_start() {
    compose up -d --remove-orphans 9>&- && wait_until_answering ||
        die "$APP_NAME did not start: docker compose -p $PROJECT logs -n 50"
}

app_stop() { compose stop; }

app_is_running() { is_answering "$PROJECT"; }

# Asks the container directly, not through its port on this computer, so it also
# works for the throwaway copy in app_try, which has no ports.
is_answering() {   # is_answering <project>
    local id ip image port
    id="$(docker ps -q --filter "label=com.docker.compose.project=$1" \
        --filter "label=com.docker.compose.service=$WEB_SERVICE" 2>/dev/null | head -1)"
    [[ -n "$id" ]] && read -r image port <<<"$(stack web)" && [[ -n "$port" ]] || return 1
    for ip in $(docker inspect --format '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$id" 2>/dev/null); do
        curl -fsS -m 5 -o /dev/null --noproxy '*' --connect-to "::$ip:" \
            "http://127.0.0.1:$port$CHECK_PATH" 2>/dev/null && return 0
    done
    return 1
}

wait_until_answering() {   # wait_until_answering [project]
    local _
    for _ in $(seq 1 90); do
        is_answering "${1:-$PROJECT}" && return 0
        sleep 1
    done
    return 1
}

# Some images make a volume by themselves when compose.yaml does not name one.
warn_unnamed_volumes() {
    local known name where
    known="$(volumes | cut -d' ' -f2)"
    while read -r name where; do
        [[ -z "$name" ]] || grep -qxF -- "$name" <<<"$known" ||
            warn "data in $where is NOT backed up. If it matters, give it a volume in compose.yaml."
    done < <(docker ps -q --filter "label=com.docker.compose.project=$PROJECT" | xargs -r docker inspect \
        --format '{{$c := .Name}}{{range .Mounts}}{{if eq .Type "volume"}}{{.Name}} {{$c}}:{{.Destination}}{{println}}{{end}}{{end}}')
}

# ---- Backups --------------------------------------------------------------

volumes() { stack volumes "$@"; }

# Docker's volumes belong to root, so a small container without network reads and
# writes them.
in_volume() {   # in_volume <volume>[:ro] <command>
    local volume="${1%:ro}" mode="rw"
    [[ "$1" != *:ro ]] || mode="ro"
    docker run --rm -i --network none --label "$TEST_LABEL" -v "$volume:/data:$mode" "$HELPER" "${@:2}" 9>&-
}

# Copy the live data into folder $1, one file per volume. The app is started again even
# if this is cut off; if that is impossible, the note "paused" makes the next backup
# start it. The copy still counts then, so a broken app can be saved before a restore.
app_dump() (
    stack check || exit 1
    list="$(volumes)" && running="$(running_containers)" || exit 1
    if [[ -n "$running" || -e "$STATUS/paused" ]]; then   # otherwise stopped on purpose
        touch "$STATUS/paused"
        trap 'rc=$?; trap - EXIT; (app_start) && rm -f -- "$STATUS/paused"; exit "$rc"' EXIT
        trap 'exit 1' INT TERM HUP
    fi
    app_stop && running="$(running_containers)" || exit 1
    [[ -z "$running" ]] || { warn "some containers did not stop"; exit 1; }
    while read -r key volume; do
        in_volume "$volume:ro" tar -c --numeric-owner -C /data -f - . </dev/null > "$1/$key.tar" || exit 1
    done <<<"$list"
)

running_containers() { docker ps -q --filter "label=com.docker.compose.project=$PROJECT"; }

app_verify() { check_tars "$1"/*.tar; }   # check the data in folder $1 and describe it

# Is there anything worth saving? Any file at all counts. If Docker cannot tell, this
# says "not empty", so a restore never skips the safety copy by mistake.
app_is_empty() {
    local list existing key volume file
    list="$(volumes)" && existing="$(docker volume ls -q)" || return 1
    while read -r key volume; do
        grep -qxF -- "$volume" <<<"$existing" || continue
        file="$(in_volume "$volume:ro" find /data -type f </dev/null)" || return 1
        [[ -z "$file" ]] || return 1
    done <<<"$list"
}

# Replace everything in a volume with a file from a backup. A volume that is newer
# than the backup has no file there and becomes empty.
fill_volume() {   # fill_volume <project> <name in compose.yaml> <volume> <folder with a backup>
    local file="$4/$2.tar"
    [[ -n "$(docker volume ls -q --filter "name=^$3\$")" ]] ||
        docker volume create --label "com.docker.compose.project=$1" \
            --label "com.docker.compose.volume=$2" ${5:+--label "$5"} "$3" >/dev/null || return 1
    in_volume "$3" find /data -mindepth 1 -delete </dev/null || return 1
    [[ ! -e "$file" ]] || in_volume "$3" tar -x -p --numeric-owner -C /data -f - < "$file"
}

require_matching_volumes() {   # require_matching_volumes <folder with a backup> <list>
    local file key
    for file in "$1"/*.tar; do
        key="${file##*/}"; key="${key%.tar}"
        grep -q "^$key " <<<"$2" || die "the backup has a volume $key, but compose.yaml does not"
    done
}

app_load() {     # replace the live data with the backup in folder $1
    local list key volume
    stack check && list="$(volumes)" || exit 1
    require_matching_volumes "$1" "$list"
    data_unfinished restore
    # Removed, not just stopped, so a power cut cannot start it with half its data.
    compose down --remove-orphans || die "could not stop $APP_NAME"
    while read -r key volume; do
        fill_volume "$PROJECT" "$key" "$volume" "$1" ||
            die "loading the backup failed and $APP_NAME is stopped. Try: ./app restore"
    done <<<"$list"
    data_complete
    rm -f -- "$STATUS/paused"
    app_install
}

# Load backup $1 into a throwaway copy of the app described by folder $2, and
# check that it really starts. The copy cannot reach the internet or the real app,
# and is always deleted.
app_try() {
    local name="$PROJECT-test-$$" rc=1 list plan key volume
    stack check "$2" && list="$(volumes "$2")" && plan="$(stack test "$2" "$name")" || return 1
    require_matching_volumes "$1" "$list"
    remove_test_copies
    while read -r key volume; do
        fill_volume "$name" "$key" "${name}_$key" "$1" "$TEST_LABEL" || { remove_test_copies; return 1; }
    done <<<"$list"
    if docker --log-level error compose --progress quiet --env-file /dev/null -p "$name" -f - up -d <<<"$plan" 9>&-; then
        wait_until_answering "$name" && rc=0
    fi
    (( rc == 0 )) || docker compose -p "$name" logs --tail 20 >&2 || true
    remove_test_copies
    return "$rc"
}

remove_test_copies() {   # replaces the Podman version in common.sh
    local filter="label=$TEST_LABEL"
    {
        docker ps -aq --filter "$filter" | xargs -r docker rm -f -v
        docker network ls -q --filter "$filter" | xargs -r docker network rm
        docker volume ls -q --filter "$filter" | xargs -r docker volume rm -f
    } >/dev/null 2>&1
    return 0
}

# ---- Updating -------------------------------------------------------------

# Changes the image of WEB_SERVICE, and of other services that use the same image.
app_update() {
    local version="${1:-}" image port digest old_image pattern before
    [[ "$version" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "usage: ./app update <version>"
    read -r old_image port <<<"$(stack web)"
    pattern="$(sed 's/[][\.*^$|]/\\&/g' <<<"$old_image")"
    pattern="^\( *image: *[\"']\{0,1\}\)$pattern\([\"']\{0,1\} *\)\$"
    [[ -n "$old_image" ]] && grep -q "$pattern" "$COMPOSE_FILE_PATH" ||
        die "write the full image and version of $WEB_SERVICE in compose.yaml, without variables"
    image="${old_image%@*}"
    [[ "${image##*/}" != *:* ]] || image="${image%:*}"
    image="$image:$version"

    say "Downloading $version..."
    docker pull --quiet "$image" >/dev/null || die "could not download $image"
    digest="$(docker image inspect --format '{{index .RepoDigests 0}}' "$image" | sed 's/.*@//')"
    [[ "$digest" == sha256:* ]] || die "could not read the image digest"

    do_backup pre-update   # stops here if it fails
    before="$NEW_BACKUP"

    # The digest pins the exact build, so it cannot change by itself.
    sed -i "s|$pattern|\1$image@$digest\2|" "$COMPOSE_FILE_PATH"
    if compose up -d --remove-orphans 9>&- && wait_until_answering; then
        say "$APP_NAME $version is running."
        return 0
    fi

    cat >&2 <<TEXT
ERROR: $APP_NAME $version did not start properly.
Logs: docker compose -p $PROJECT logs -n 100

To go back to the previous version:
  1. In system/container/compose.yaml, change $image@$digest
     back to $old_image
  2. ./app restore --skip-safety-copy $before
TEXT
    exit 1
}
