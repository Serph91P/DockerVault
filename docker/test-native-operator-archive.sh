#!/usr/bin/env bash
# Exercise the normal installed worker and authenticated backup/restore routes.
set -euo pipefail
[[ ${RUNNER_ENVIRONMENT:-} == github-hosted ]] || { printf 'GitHub-hosted matrix required\n' >&2; exit 2; }
image=${1:?pass the already imported native package}
head=${2:?pass the exact checked-out revision}
config=$(docker image inspect -f '{{.Id}}' "$image")
platform=$(docker image inspect -f '{{.Os}}/{{.Architecture}}' "$image")
revision=$(docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$image")
[[ "$revision" =~ ^[a-f0-9]{40}$ && "$revision" == "$head" ]]
[[ "$platform" == linux/amd64 || "$platform" == linux/arm64 ]]
source=/mnt/dockervault-archive-source
fixture=$(mktemp -d)
containers=() volumes=() observer= app= phase=fixture
cleanup() {
    local code=$? id i
    set +e
    if [[ -n "$observer" ]]; then kill "$observer" 2>/dev/null; wait "$observer" 2>/dev/null; fi
    if ((code != 0)); then printf 'Operator archive failed at %s (%s %s)\n' "$phase" "$platform" "$revision" >&2; fi
    for ((i=${#containers[@]}-1; i>=0; i--)); do
        id=${containers[i]}
        docker rm -fv "$id" >/dev/null || code=1
        if docker container inspect "$id" >/dev/null 2>&1; then code=1; fi
    done
    for id in "${volumes[@]}"; do
        if docker volume inspect "$id" >/dev/null 2>&1; then code=1; fi
    done
    rm -rf -- "$fixture" || code=1
    [[ ! -e "$fixture" ]] || code=1
    if ((code == 0)); then printf 'PASS: operator archive test containers, volumes and fixture removed\n'; fi
    exit "$code"
}
trap cleanup EXIT
mkdir -m 0755 "$fixture/source" "$fixture/recovered"
# Both host directories stay runner-owned for cleanup.
chmod 0777 "$fixture/recovered"
seed=$(docker create --pull=never --network none --entrypoint sh \
    --tmpfs /app/data --tmpfs /backups \
    --mount "type=bind,src=$fixture/source,dst=/fixture" "$image" -ec '
    printf "operator-only synthetic bytes\n" >/fixture/payload
    dd if=/dev/urandom of=/fixture/hold bs=1M count=32 status=none
    chown 999:999 /fixture/payload /fixture/hold
    chmod 0400 /fixture/payload /fixture/hold
    sha256sum /fixture/payload /fixture/hold
')
containers+=("$seed")
expected=$(docker start -a "$seed")
[[ $(docker inspect -f '{{.State.ExitCode}}' "$seed") == 0 ]]
payload_sha=$(cut -d' ' -f1 <<< "${expected%%$'\n'*}")
hold_sha=$(cut -d' ' -f1 <<< "${expected##*$'\n'}")
[[ "$payload_sha" =~ ^[a-f0-9]{64}$ && "$hold_sha" =~ ^[a-f0-9]{64}$ ]]

start_app() {
    local id
    app=$(docker create --pull=never --network none --cpus 2 --memory 4g "$@" "$image")
    containers+=("$app")
    while IFS= read -r id; do
        if [[ -n "$id" && " ${volumes[*]} " != *" $id "* ]]; then volumes+=("$id"); fi
    done < <(docker inspect "$app" | jq -r '.[0].Mounts[] | select(.Type=="volume") | .Name')
    [[ $(docker inspect -f '{{.Image}}' "$app") == "$config" ]]
    docker start "$app" >/dev/null
    for ((attempt=0; attempt<45; attempt++)); do
        if docker exec "$app" curl -fsS --max-time 2 http://127.0.0.1/health 2>/dev/null | jq -e '.status=="healthy"' >/dev/null; then return; fi
        sleep 1
    done
    return 1
}
api() {
    local method=$1 path=$2; shift 2
    docker exec -i -u 1000:1000 "$app" curl -fsS --max-time 45 -b /tmp/operator-cookie \
        -H 'Content-Type: application/json' -X "$method" "$@" "http://127.0.0.1/api/v1$path"
}
credentials=$(jq -nc --arg p "$(tr -d '-' </proc/sys/kernel/random/uuid)" '{username:"operator-fixture",password:$p,confirm_password:$p}')
authenticate() { printf '%s' "$credentials" | api POST "/auth/$1" -c /tmp/operator-cookie --data-binary @- >/dev/null; }
plan() {
    jq -nc --arg path "$1" --arg name "$2" '{name:$name,target_type:"path",host_path:$path,stop_container:false,compression_enabled:true,remote_storage_ids:[],delete_local_after_sync:false}' |
        api POST /targets --data-binary @- | jq -er '.id | numbers'
}
submit() { api POST /backups --data "{\"target_id\":$1,\"backup_type\":\"full\"}" | jq -er '.id | numbers'; }
await_result() {
    local detail status
    for ((attempt=0; attempt<120; attempt++)); do
        detail=$(api GET "/backups/$1")
        status=$(jq -er .status <<< "$detail")
        case "$status" in completed|failed|cancelled) [[ "$status" == "$2" ]] || return 1; printf '%s\n' "$detail"; return;; esac
        sleep .25
    done
    return 1
}
worker=/usr/local/libexec/dockervault-archive-worker
observe() {
    docker exec "$app" sh -ec '
        for unused in $(seq 1 2000); do
            for proc in /proc/[0-9]*; do
                [ -r "$proc/comm" ] || continue
                read -r name <"$proc/comm" 2>/dev/null || continue
                case "$name" in dockervault-arc*) ;; *) continue;; esac
                cmd=$(tr "\000" " " <"$proc/cmdline" 2>/dev/null) || continue
                [ "$cmd" = "$1 --operator-mount " ] || continue
                ids=$(awk "/^Uid:/ {print \$2,\$3}" "$proc/status") || continue
                [ "$ids" = "1000 0" ] || continue
                if [ "$2" = pause ]; then kill -STOP "${proc#/proc/}" || continue; fi
                printf "%s\n" "${proc#/proc/}"
                exit 0
            done
            sleep .01
        done
        exit 1
    ' sh "$worker" "${1:-watch}"
}
no_worker() {
    docker exec "$app" sh -ec '
        for f in /proc/[0-9]*/comm; do
            read -r name <"$f" 2>/dev/null || continue
            case "$name" in dockervault-arc*|sudo) exit 1;; esac
        done
    '
}
no_worker_launch_for() {
    local log
    log=$(docker logs "$app" 2>&1)
    [[ "$log" != *'Starting operator archive worker'* ]]
}
archive_snapshot() {
    docker exec -u 1000:1000 "$app" sh -ec '
        stat -c "%u:%g:%a:%s:%i" "$1"
        sha256sum "$1"
        find /backups -type f | LC_ALL=C sort
    ' sh "$1"
}

phase=operator-backup
start_app --mount "type=bind,src=$fixture/source,dst=$source,readonly"
backup_app=$app
authenticate setup
[[ $(docker inspect "$app" | jq -er --arg source "$source" '.[0].Mounts[] | select(.Destination==$source and .Type=="bind") | .RW') == false ]]
docker exec -u 1000:1000 "$app" sh -ec 'test ! -r "$1/payload"' sh "$source"
source_snapshot() { docker exec "$app" sh -ec 'cd "$1"; stat -c "%u:%g:%a:%s:%y" payload hold; sha256sum payload hold' sh "$source"; }
original_source=$(source_snapshot)
operator_plan=$(plan "$source" 'Operator fixture')
observe >"$fixture/observer" & observer=$!
backup=$(submit "$operator_plan")
detail=$(await_result "$backup" completed)
wait "$observer"; observer=
read -r helper_pid <"$fixture/observer"
[[ "$helper_pid" =~ ^[1-9][0-9]*$ ]]
no_worker
archive=$(jq -er '.file_path | strings | select(startswith("/backups/"))' <<< "$detail")
original_snapshot=$(archive_snapshot "$archive")
[[ "$original_snapshot" == 1000:1000:600:* ]]
checksum=$(docker exec -u 1000:1000 "$app" sha256sum "$archive" | cut -d' ' -f1)
length=$(docker exec -u 1000:1000 "$app" stat -c %s "$archive")
jq -e --arg checksum "$checksum" --argjson length "$length" '.checksum==$checksum and .file_size==$length and .local_available==true' <<< "$detail" >/dev/null
for name in payload hold; do
    actual=$(docker exec -u 1000:1000 "$app" tar -xOzf "$archive" "${source##*/}/$name" | sha256sum | cut -d' ' -f1)
    if [[ "$name" == payload ]]; then [[ "$actual" == "$payload_sha" ]]; else [[ "$actual" == "$hold_sha" ]]; fi
done
printf 'PASS: normal backup %s helper PID=%s real/effective UID=1000/0 reaped, archive UID/GID/mode=1000/1000/600 bytes=%s SHA256=%s image=%s\n' "$backup" "$helper_pid" "$length" "$checksum" "$config"

phase=worker-rejections
# Invalid JSON and a request-supplied source field must emit no archive bytes.
for invalid in 'not JSON' '{"version":1,"compress":false,"sources":[["fixture","/tmp/operator-unapproved"]]}'; do
    if printf '%s' "$invalid" | docker exec -i -u 1000:1000 "$app" sudo -n "$worker" --operator-mount | wc -c >"$fixture/rejected-bytes"; then exit 1; fi
    [[ $(<"$fixture/rejected-bytes") == 0 ]]
done
# A separate protected path is an ordinary unprivileged source, even with the opt-in present.
unapproved=/tmp/operator-unapproved
docker exec "$app" sh -ec 'mkdir -m 0755 "$1"; install -o 999 -g 999 -m 0400 /dev/null "$1/payload"' sh "$unapproved"
neg=$(plan "$unapproved" 'Unapproved fixture')
bad=$(submit "$neg"); await_result "$bad" failed >/dev/null
[[ $(archive_snapshot "$archive") == "$original_snapshot" ]]
no_worker
printf 'PASS: invalid helper input and unapproved normal source rejected; prior archive unchanged\n'

phase=separate-restore
catalog=$(docker inspect "$app" | jq -er '.[0].Mounts[] | select(.Destination=="/app/data" and .Type=="volume") | .Name')
archives=$(docker inspect "$app" | jq -er '.[0].Mounts[] | select(.Destination=="/backups" and .Type=="volume") | .Name')
docker stop -t 30 "$app" >/dev/null
[[ $(docker inspect -f '{{.State.Running}} {{.State.ExitCode}}' "$backup_app") == 'false 0' ]]
start_app --mount "type=volume,src=$catalog,dst=/app/data" \
    --mount "type=volume,src=$archives,dst=/backups" \
    --mount "type=bind,src=$fixture/recovered,dst=$source"
recovery_app=$app
[[ "$app" != "$backup_app" ]]
service=$(docker exec "$app" s6-svstat -o pid /run/dockervault/services/backend)
[[ $(docker exec "$app" awk '/^Uid:/ {print $2,$3}' "/proc/$service/status") == '1000 1000' ]]
docker exec -u 1000:1000 "$app" sh -ec 'test -w "$1"; test -z "$(ls -A "$1")"' sh "$source"
authenticate login
fingerprint=$(api POST "/backups/$backup/restore-review" --data '{"destination_type":"original"}' |
    jq -er --arg source "$source" 'select(.destination.path==$source and .key_required==false) | .fingerprint | strings | select(length>0)')
jq -nc --arg fingerprint "$fingerprint" '{destination_type:"original",review_fingerprint:$fingerprint}' |
    api POST "/backups/$backup/restore" --data-binary @- | jq -e '.status=="restored"' >/dev/null
for name in payload hold; do
    actual=$(docker exec -u 1000:1000 "$app" sha256sum "$source/$name" | cut -d' ' -f1)
    if [[ "$name" == payload ]]; then [[ "$actual" == "$payload_sha" ]]; else [[ "$actual" == "$hold_sha" ]]; fi
done
[[ $(archive_snapshot "$archive") == "$original_snapshot" ]]
no_worker_launch_for
no_worker
printf 'PASS: same package, preserved catalog/archive, original-path restore into a fresh target as UID 1000\n'

phase=mount-negative
# The fresh target is writable: a protected synthetic additional file is not readable via backup.
docker exec "$app" sh -ec 'install -o 999 -g 999 -m 0400 /dev/null "$1/unreadable"' sh "$source"
bad=$(submit "$operator_plan"); await_result "$bad" failed >/dev/null
no_worker_launch_for
[[ $(archive_snapshot "$archive") == "$original_snapshot" ]]
no_worker
# An ordinary directory at the exact reserved path must also stay unprivileged.
start_app
authenticate setup
docker exec "$app" sh -ec 'mkdir -m 0755 "$1"; install -o 999 -g 999 -m 0400 /dev/null "$1/payload"' sh "$source"
neg=$(plan "$source" 'Absent mount fixture')
bad=$(submit "$neg"); await_result "$bad" failed >/dev/null
no_worker_launch_for
no_worker
printf 'PASS: writable bind mount and absent mount both prevent a privileged launch\n'

phase=owned-timeout
# The last start above used its own volumes. Stop the recovery writer first.
docker stop -t 30 "$recovery_app" >/dev/null
[[ $(docker inspect -f '{{.State.Running}} {{.State.ExitCode}}' "$recovery_app") == 'false 0' ]]
start_original() {
    start_app --mount "type=volume,src=$catalog,dst=/app/data" \
        --mount "type=volume,src=$archives,dst=/backups" \
        --mount "type=bind,src=$fixture/source,dst=$source,readonly" "$@"
    authenticate login
}
start_original --env TAR_WORKER_TIMEOUT=3
observe pause >"$fixture/timeout-observer" & observer=$!
bad=$(submit "$operator_plan")
wait "$observer"; observer=
await_result "$bad" failed >/dev/null
docker logs "$app" 2>&1 | grep 'Operator archive worker settled' | grep 'TimedOut'
no_worker
[[ $(archive_snapshot "$archive") == "$original_snapshot" && $(source_snapshot) == "$original_source" ]]
docker stop -t 30 "$app" >/dev/null
[[ $(docker inspect -f '{{.State.Running}} {{.State.ExitCode}}' "$app") == 'false 0' ]]
printf 'PASS: timed out worker reaped, no new archive, original source and archive unchanged\n'

phase=owned-shutdown
start_original --env SHUTDOWN_TIMEOUT=1
observe pause >"$fixture/shutdown-observer" & observer=$!
bad=$(submit "$operator_plan")
wait "$observer"; observer=
docker stop -t 30 "$app" >/dev/null
[[ $(docker inspect -f '{{.State.Running}} {{.State.ExitCode}}' "$app") == 'false 0' ]]
docker logs "$app" 2>&1 | grep 'Operator archive worker settled' | grep 'Cancelled'
start_original
await_result "$bad" failed >/dev/null
no_worker
[[ $(archive_snapshot "$archive") == "$original_snapshot" && $(source_snapshot) == "$original_source" ]]
printf 'PASS: shutdown cancelled and settled paused worker before clean exit, with archive and source unchanged\n'
