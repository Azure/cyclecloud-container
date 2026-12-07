#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 ]]; then
    echo "Usage: bash $0 IMAGE [STARTUP_TIMEOUT_SECONDS (default: 900)]" >&2
    exit 2
fi

image=$1
startup_timeout=${2:-900}
if [[ ! $startup_timeout =~ ^[1-9][0-9]{0,4}$ ]]; then
    echo "Startup timeout must be a positive integer of at most five digits." >&2
    exit 2
fi

tests_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$tests_dir/container-engine.sh"

if ! command -v openssl >/dev/null; then
    echo "Required tool not found: openssl" >&2
    exit 1
fi
"$CONTAINER_ENGINE" image inspect "$image" >/dev/null

container_id=
test_workdir=
upgrade_image=
cleanup() {
    result=$?
    trap - EXIT
    if [[ -n $container_id ]]; then
        if (( result != 0 )); then
            echo "FAIL: CycleCloud container smoke test; last 100 startup log lines:" >&2
            "$CONTAINER_ENGINE" logs --tail 100 "$container_id" >&2 || true
        fi
        if ! "$CONTAINER_ENGINE" rm --force --volumes "$container_id" >/dev/null; then
            echo "Failed to remove test container: $container_id" >&2
            exit 1
        fi
    fi
    if [[ -n $test_workdir ]]; then
        if ! "$CONTAINER_ENGINE" run --rm --pull=never --network none --user 0:0 \
            --mount "type=bind,source=$test_workdir,target=/smoke" \
            --entrypoint /bin/bash "$image" \
            -c 'rm -rf -- /smoke/work /smoke/config /smoke/data /smoke/logs /smoke/.ssh /smoke/system'; then
            echo "Failed to clean test volume directories: $test_workdir" >&2
            result=1
        elif ! rmdir -- "$test_workdir"; then
            echo "Failed to remove test working directory: $test_workdir" >&2
            result=1
        fi
    fi
    if [[ -n $upgrade_image ]] && ! "$CONTAINER_ENGINE" image rm "$upgrade_image" >/dev/null; then
        echo "Failed to remove upgrade test image: $upgrade_image" >&2
        result=1
    fi
    exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

prepare_empty_volumes() {
    local directory
    test_workdir=$(mktemp -d "$PWD/.cyclecloud-smoke.XXXXXX")
    for directory in work config data; do
        mkdir "$test_workdir/$directory"
    done
    # Match the writable volume ownership supplied by Kubernetes, without host sudo.
    "$CONTAINER_ENGINE" run --rm --pull=never --network none --user 0:0 \
        --mount "type=bind,source=$test_workdir,target=/smoke" \
        --entrypoint /bin/bash "$image" \
        -c 'chown 0:1169 /smoke/work /smoke/config /smoke/data
            chmod 2775 /smoke/work /smoke/config /smoke/data'
    for directory in work config data; do
        if [[ -n $(find "$test_workdir/$directory" -mindepth 1 -print -quit) ]]; then
            echo "FAIL: volume directory is not empty: $test_workdir/$directory" >&2
            exit 1
        fi
    done
}

prepare_ephemeral_volumes() {
    "$CONTAINER_ENGINE" run --rm --pull=never --network none --user 0:0 \
        --mount "type=bind,source=$test_workdir,target=/smoke" \
        --entrypoint /bin/bash "$image" \
        -ec 'rm -rf -- /smoke/logs /smoke/.ssh /smoke/system
             mkdir /smoke/logs /smoke/.ssh /smoke/system
             chown 0:1169 /smoke/logs /smoke/.ssh /smoke/system
             chmod 2775 /smoke/logs /smoke/.ssh /smoke/system'
}

# Simulate a newer image: one new and one changed file in the stashed config,
# and one new file in the stashed system directory.
build_upgrade_image() {
    upgrade_image="cyclecloud-smoke-upgrade:$$-$RANDOM"
    "$CONTAINER_ENGINE" build --quiet --pull=false --network none --tag "$upgrade_image" - >/dev/null <<EOF
FROM $image
USER root
RUN echo smoke-upgrade > /opt_cycle_server/config/init/smoke-upgrade.txt \
    && echo '/* smoke-upgrade */' >> /opt_cycle_server/config/web/theme.css \
    && echo smoke-upgrade > /opt_cycle_server/system/smoke-upgrade.txt \
    && chown cycle_server:cycle_server /opt_cycle_server/config/init/smoke-upgrade.txt /opt_cycle_server/system/smoke-upgrade.txt
USER cycle_server
EOF
}

for test_case in image empty-volumes existing-volumes upgrade; do
    echo "----------------------------------------"
    echo "Test case: $test_case"
    echo "----------------------------------------"

    echo "Testing startup: $test_case"
    mount_args=()
    run_image=$image
    if [[ $test_case == empty-volumes ]]; then
        prepare_empty_volumes
    elif [[ $test_case == upgrade ]]; then
        build_upgrade_image
        run_image=$upgrade_image
    fi
    if [[ $test_case != image ]]; then
        prepare_ephemeral_volumes
        mount_args+=(--read-only
            --tmpfs /tmp:rw,exec,nosuid,mode=1777)
        for directory in work config data logs .ssh system; do
            mount_args+=(--mount "type=bind,source=$test_workdir/$directory,target=/opt/cycle_server/$directory")
        done
    fi

    # Disposable credential; the logs are checked below to ensure it is never printed.
    test_password="Aa1!$(openssl rand -hex 24)"
    container_id=$("$CONTAINER_ENGINE" run --detach --pull=never --network none \
        "${mount_args[@]}" \
        --env "CYCLECLOUD_PASSWORD=$test_password" \
        --env CYCLECLOUD_USERNAME=smoke-admin \
        --env USE_WORKLOAD_IDENTITY=false \
        --env GENERATE_CS_CONFIG=true \
        --env ENTRA_ENABLED=false \
        --env ENTRA_USERNAME=smoke-admin \
        --env ENTRA_UID=19000 \
        --env DRYRUN=--dryrun \
        --env NO_DEFAULT_ACCOUNT=--noDefaultAccount \
        --env CYCLECLOUD_WEBSERVER_MAX_HEAP_SIZE=1024M \
        --env CYCLECLOUD_WEBSERVER_PORT=8080 \
        --env CYCLECLOUD_WEBSERVER_SSL_PORT=8443 \
        --env CYCLECLOUD_WEBSERVER_CLUSTER_PORT=9443 \
        --env CYCLECLOUD_HOSTNAME=localhost \
        --env CYCLECLOUD_FORCE_DELETE_VMS=false \
        --env CYCLECLOUD_FORCE_DELETE_VMSS=false \
        --entrypoint /bin/bash "$run_image" \
        -ec '
            if [[ $1 != image ]]; then
                test "$(id -u)" = 1169
                test "$(id -g)" = 1169
                for directory in work config data system logs .ssh; do
                    path="/opt/cycle_server/$directory"
                    test "$(stat -c "%u:%g:%a" "$path")" = 0:1169:2775
                    test -w "$path"
                done
            fi
            touch /tmp/cyclecloud-smoke-started
            exec /bin/bash /cs-install/scripts/run_cyclecloud.sh
        ' -- "$test_case")

    if [[ $test_case != image ]]; then
        if [[ $("$CONTAINER_ENGINE" inspect --format '{{.HostConfig.ReadonlyRootfs}}' "$container_id") != true ]]; then
            echo "FAIL: volume test container must have a read-only root filesystem." >&2
            exit 1
        fi
        echo "PASS: volume test container has a read-only root filesystem."
    fi

    actual_user=$("$CONTAINER_ENGINE" exec "$container_id" id -un)
    actual_uid=$("$CONTAINER_ENGINE" exec "$container_id" id -u)
    actual_gid=$("$CONTAINER_ENGINE" exec "$container_id" id -g)
    if [[ $actual_user != cycle_server || $actual_uid != 1169 || $actual_gid != 1169 ]]; then
        echo "FAIL: expected cycle_server (1169:1169), got $actual_user ($actual_uid:$actual_gid)." >&2
        exit 1
    fi
    "$CONTAINER_ENGINE" exec "$container_id" /bin/bash -c \
        'test "$(awk "/^Uid:/ {print \$2}" /proc/1/status)" = 1169'
    echo "PASS: default runtime user and startup process are non-root (cycle_server, UID 1169)."

    deadline=$((SECONDS + startup_timeout))
    healthy=false
    while (( SECONDS < deadline )); do
        if [[ $("$CONTAINER_ENGINE" inspect --format '{{.State.Running}}' "$container_id") != true ]]; then
            echo "FAIL: container exited before startup completed." >&2
            exit 1
        fi
        # Persisted CLI config must be refreshed by this container's startup.
        if "$CONTAINER_ENGINE" exec "$container_id" /bin/bash -ec '
            config=/opt/cycle_server/work/cli-home/.cycle/config.ini
            test -s "$config"
            test "$config" -nt /tmp/cyclecloud-smoke-started
        '; then
            if http_code=$("$CONTAINER_ENGINE" exec "$container_id" curl --insecure --silent --show-error \
                --connect-timeout 2 --max-time 5 --output /dev/null \
                --write-out '%{http_code}' https://localhost:8443/health_monitor); then
                if [[ $http_code == 200 ]]; then
                    "$CONTAINER_ENGINE" exec "$container_id" /opt/cycle_server/cycle_server status
                    echo "PASS: CLI initialized, CycleCloud is running, and HTTPS /health_monitor returns 200."
                    healthy=true
                    break
                fi
                echo "Waiting for health_monitor: HTTP $http_code." >&2
            fi
        fi
        sleep 2
    done

    if [[ $healthy != true ]]; then
        echo "FAIL: startup and service health did not pass within ${startup_timeout}s." >&2
        exit 1
    fi

    # Capture first: with pipefail, grep -q closing the pipe early would hide a match.
    container_logs=$("$CONTAINER_ENGINE" logs "$container_id" 2>&1)
    if grep -qF -- "$test_password" <<<"$container_logs"; then
        echo "FAIL: the CycleCloud password appears in the container logs." >&2
        exit 1
    fi
    echo "PASS: the CycleCloud password does not appear in the container logs."

    if [[ $test_case != image ]]; then
        "$CONTAINER_ENGINE" exec "$container_id" /bin/bash -ec '
            for directory in work system config data logs .ssh; do
                test "$(stat -c "%u:%g:%a" "/opt/cycle_server/$directory")" = 0:1169:2775
                test -w "/opt/cycle_server/$directory"
            done
            cmp /opt_cycle_server/system/version /opt/cycle_server/system/version
            test -s /opt/cycle_server/config/cycle_server.properties
            test -s /opt/cycle_server/data/ads/master.logfile
            test -d /opt/cycle_server/work/staging
        '
        echo "PASS: ephemeral system directory was populated from the container image."
        if [[ $test_case == empty-volumes ]]; then
            # Simulate an older persisted config: drop a file the image provides
            # and locally modify another that must not be overwritten.
            "$CONTAINER_ENGINE" exec "$container_id" /bin/bash -ec '
                for directory in work config data; do
                    printf "%s\n" "$directory" > "/opt/cycle_server/$directory/.smoke-persistence"
                done
                rm -f /opt/cycle_server/config/init/README.txt
                printf "/* smoke-local-edit */\n" >> /opt/cycle_server/config/web/theme.css
            '
            echo "PASS: empty host-mounted work, config, and data directories were initialized."
        else
            "$CONTAINER_ENGINE" exec "$container_id" /bin/bash -ec '
                for directory in work config data; do
                    test "$(cat "/opt/cycle_server/$directory/.smoke-persistence")" = "$directory"
                done
                cmp /opt_cycle_server/config/init/README.txt /opt/cycle_server/config/init/README.txt
                grep -qF "/* smoke-local-edit */" /opt/cycle_server/config/web/theme.css
            '
            echo "PASS: existing volumes retained markers; persisted config gained missing image files without overwriting local edits."
        fi
        if [[ $test_case == upgrade ]]; then
            "$CONTAINER_ENGINE" exec "$container_id" /bin/bash -ec '
                cmp /opt_cycle_server/config/init/smoke-upgrade.txt /opt/cycle_server/config/init/smoke-upgrade.txt
                if grep -qF "/* smoke-upgrade */" /opt/cycle_server/config/web/theme.css; then exit 1; fi
                cmp /opt_cycle_server/system/smoke-upgrade.txt /opt/cycle_server/system/smoke-upgrade.txt
            '
            echo "PASS: upgraded image added its new config file, kept the persisted config file, and replaced system."
        fi
    fi

    "$CONTAINER_ENGINE" exec "$container_id" /opt/cycle_server/cycle_server stop
    "$CONTAINER_ENGINE" rm --force --volumes "$container_id" >/dev/null
    container_id=
    unset test_password
done
