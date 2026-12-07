#!/usr/bin/env bash
set -euo pipefail
trap 'echo "FAIL: mount regression at line $LINENO." >&2' ERR

if [[ ${1:-} != --container ]]; then
    if [[ $# != 1 ]]; then
        echo "Usage: bash $0 IMAGE" >&2
        exit 2
    fi
    tests_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
    source "$tests_dir/container-engine.sh"
    exec "$CONTAINER_ENGINE" run --rm --pull=never --network none --read-only --user 0:0 \
        --tmpfs /tmp:mode=1777 \
        --tmpfs /opt/cycle_server/system:rw,exec,mode=2775 \
        --tmpfs /opt/cycle_server/config:rw,exec,mode=2775 \
        --tmpfs /opt/cycle_server/work:rw,exec,mode=2775 \
        --tmpfs /opt/cycle_server/data:mode=2775 \
        --tmpfs /opt/cycle_server/data/ads:exec \
        --tmpfs /opt/cycle_server/logs:mode=2775 \
        --tmpfs /opt/cycle_server/util:rw,exec,mode=2775 \
        --tmpfs /opt_cycle_server \
        --tmpfs /test-bin:exec \
        --mount "type=bind,source=$tests_dir/mounts.sh,target=/mounts.sh,readonly" \
        --mount "type=bind,source=$tests_dir/../scripts/run_cyclecloud.sh,target=/run_cyclecloud.sh,readonly" \
        --entrypoint /bin/bash "$1" /mounts.sh --container
fi

export MOCK_STARTUP_SUCCESS_CODE=73

command -v setpriv >/dev/null
# Podman may seed tmpfs mounts from the image; start with empty fixtures on both engines.
for directory in /opt/cycle_server/{system,config,work,data/ads,logs,util} /opt_cycle_server /test-bin; do
    find "$directory" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
done
find /opt/cycle_server/data -mindepth 1 -maxdepth 1 ! -name ads -exec rm -rf -- {} +

same_contents() {
    test "$(sha256sum < "$1")" = "$(sha256sum < "$2")"
}

mkdir -p /opt/cycle_server/{system,config,work,logs} \
    /opt_cycle_server/{system,config,work,data/ads}
chown 0:1169 /opt/cycle_server/{system,config,work,data,logs,util}
cat > /test-bin/python3 <<'EOF'
#!/bin/bash
touch /tmp/installer-reached
printf '%s\0' "${@:2}" > /tmp/installer-args
exit "$MOCK_STARTUP_SUCCESS_CODE"
EOF
chmod 755 /test-bin/python3

run_startup() {
    local expected=${1:-$MOCK_STARTUP_SUCCESS_CODE} result=0
    if [[ $# -gt 0 ]]; then
        shift
    fi
    rm -f /tmp/installer-reached /tmp/installer-args
    setpriv --reuid=1169 --regid=1169 --clear-groups \
        env PATH="/test-bin:$PATH" "$@" \
        /bin/bash /run_cyclecloud.sh > /tmp/startup.log 2>&1 || result=$?
    if [[ $result != "$expected" ]]; then
        cat /tmp/startup.log >&2
        echo "FAIL: expected startup exit $expected, got $result." >&2
        exit 1
    fi
    if [[ ( $expected == "$MOCK_STARTUP_SUCCESS_CODE" && ! -f /tmp/installer-reached ) ||
          ( $expected != "$MOCK_STARTUP_SUCCESS_CODE" && -f /tmp/installer-reached ) ]]; then
        cat /tmp/startup.log >&2
        echo "FAIL: installer execution did not match the expected startup result." >&2
        exit 1
    fi
}

assert_installer_args() {
    local -a actual
    local index=0
    mapfile -d '' -t actual < /tmp/installer-args
    if [[ ${#actual[@]} != $# ]]; then
        printf 'FAIL: unexpected installer arguments: %q\n' "${actual[@]}" >&2
        exit 1
    fi
    for argument in "$@"; do
        if [[ ${actual[index]} != "$argument" ]]; then
            printf 'FAIL: expected %q, got %q\n' "$argument" "${actual[index]}" >&2
            exit 1
        fi
        index=$((index + 1))
    done
}

default_options=(
    --username=cc_admin --publickey= --storageAccount= --resourceGroup=
    --webServerMaxHeapSize=8192M --webServerPort=8080
    --webServerSslPort=8443 --webServerClusterPort=9443
    --webServerHostname= --storageManagedIdentity=
)
default_entra_options=(
    --entraTenantId= --entraClientId= --entraObjectId=
    --entraAuthEndpoint= --entraUsername=cc-vm-mi --entraUID=19000
)
run_startup "$MOCK_STARTUP_SUCCESS_CODE"
assert_installer_args --useManagedIdentity --generateCsConfig \
    "${default_options[@]}" "${default_entra_options[@]}"
run_startup "$MOCK_STARTUP_SUCCESS_CODE" CYCLECLOUD_USERNAME= CYCLECLOUD_WEBSERVER_MAX_HEAP_SIZE= \
    CYCLECLOUD_WEBSERVER_PORT= CYCLECLOUD_WEBSERVER_SSL_PORT= \
    CYCLECLOUD_WEBSERVER_CLUSTER_PORT= USE_WORKLOAD_IDENTITY= \
    GENERATE_CS_CONFIG= ENTRA_ENABLED= DRYRUN= NO_DEFAULT_ACCOUNT=
assert_installer_args --useManagedIdentity --generateCsConfig \
    "${default_options[@]}" "${default_entra_options[@]}"
echo "PASS: unset and empty environment values use startup defaults."

run_startup "$MOCK_STARTUP_SUCCESS_CODE" DRYRUN=--dryrun NO_DEFAULT_ACCOUNT=--noDefaultAccount \
    USE_WORKLOAD_IDENTITY=true GENERATE_CS_CONFIG=false \
    CYCLECLOUD_USERNAME='admin user *' \
    CYCLECLOUD_USER_PUBKEY=$'ssh-rsa test key\nsecond line' \
    CYCLECLOUD_STORAGE=locker CYCLECLOUD_RESOURCE_GROUP='resource group' \
    CYCLECLOUD_WEBSERVER_MAX_HEAP_SIZE=1024M CYCLECLOUD_WEBSERVER_PORT=9080 \
    CYCLECLOUD_WEBSERVER_SSL_PORT=9444 CYCLECLOUD_WEBSERVER_CLUSTER_PORT=9555 \
    CYCLECLOUD_HOSTNAME=example.test STORAGE_MANAGED_IDENTITY='/resource id/*' \
    ENTRA_UID=19001
assert_installer_args --dryrun --noDefaultAccount --useWorkloadIdentity \
    '--username=admin user *' $'--publickey=ssh-rsa test key\nsecond line' \
    --storageAccount=locker '--resourceGroup=resource group' \
    --webServerMaxHeapSize=1024M --webServerPort=9080 --webServerSslPort=9444 \
    --webServerClusterPort=9555 --webServerHostname=example.test \
    '--storageManagedIdentity=/resource id/*' \
    --entraTenantId= --entraClientId= --entraObjectId= \
    --entraAuthEndpoint= --entraUsername=cc-vm-mi --entraUID=19001
echo "PASS: overrides preserve argument boundaries and existing flag syntax."

run_startup "$MOCK_STARTUP_SUCCESS_CODE" ENTRA_ENABLED=true \
    ENTRA_TENANT_ID=tenant ENTRA_CLIENT_ID=client ENTRA_OBJECT_ID=object \
    ENTRA_AUTH_ENDPOINT=https://example.test ENTRA_USERNAME= ENTRA_UID=
assert_installer_args --useManagedIdentity --generateCsConfig --entraEnabled \
    "${default_options[@]}" \
    --entraTenantId=tenant --entraClientId=client --entraObjectId=object \
    --entraAuthEndpoint=https://example.test --entraUsername=cc-vm-mi --entraUID=19000
echo "PASS: Entra enablement is conditional and explicit arguments preserve defaults."

for ownership in 0:1169:2775 1169:1169:755; do
    IFS=: read -r uid gid mode <<< "$ownership"
    for directory in system config work data/ads; do
        root="/opt/cycle_server/$directory"
        find "$root" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
        chown "$uid:$gid" "$root"
        chmod u-s,g-s "$root"
        chmod "$mode" "$root"
        source="/opt_cycle_server/$directory"
        mkdir -p "$source/nested"
        printf 'fixture\n' > "$source/.hidden"
        printf '#!/bin/bash\nexit 0\n' > "$source/nested/executable"
        chmod 755 "$source/nested/executable"
        printf 'spaces\n' > "$source/file with spaces"
        printf 'newline\n' > "$source/"$'file\nwith newline'
        ln -sfn nested/executable "$source/link"
    done
    mkdir -p /opt_cycle_server/config/data
    printf 'import\n' > /opt_cycle_server/config/data/consumed
    chown -R 1169:1169 /opt_cycle_server
    touch /opt/cycle_server/system/stale /opt/cycle_server/data/ads/stale
    run_startup
    for directory in system config work data/ads; do
        root="/opt/cycle_server/$directory"
        test "$(stat -c '%u:%g:%a' "$root")" = "$ownership"
        same_contents "/opt_cycle_server/$directory/.hidden" "$root/.hidden"
        test -x "$root/nested/executable"
        test "$(readlink "$root/link")" = nested/executable
        same_contents "/opt_cycle_server/$directory/file with spaces" "$root/file with spaces"
        same_contents "/opt_cycle_server/$directory/"$'file\nwith newline' "$root/"$'file\nwith newline'
    done
    test ! -e /opt/cycle_server/system/stale
    test ! -e /opt/cycle_server/data/ads/stale

    printf 'local edit\n' > /opt/cycle_server/config/.hidden
    rm /opt/cycle_server/config/data/consumed
    printf 'new default\n' > /opt_cycle_server/config/.new
    chown 1169:1169 /opt_cycle_server/config/.new
    touch /opt/cycle_server/system/stale
    run_startup
    test "$(cat /opt/cycle_server/config/.hidden)" = 'local edit'
    same_contents /opt_cycle_server/config/.new /opt/cycle_server/config/.new
    test ! -e /opt/cycle_server/config/data/consumed
    test ! -e /opt/cycle_server/system/stale
    for directory in system config work data/ads; do
        test "$(stat -c '%u:%g:%a' "/opt/cycle_server/$directory")" = "$ownership"
    done

    printf 'readable default\n' > /opt_cycle_server/config/readable
    printf 'unreadable default\n' > /opt_cycle_server/config/unreadable
    chmod 000 /opt_cycle_server/config/unreadable
    run_startup 2
    grep -qF 'Permission denied' /tmp/startup.log
    same_contents /opt_cycle_server/config/readable /opt/cycle_server/config/readable
    test ! -e /opt/cycle_server/config/unreadable
    chmod 644 /opt_cycle_server/config/unreadable
    run_startup
    same_contents /opt_cycle_server/config/unreadable /opt/cycle_server/config/unreadable
    test "$(cat /opt/cycle_server/config/.hidden)" = 'local edit'
    test ! -e /opt/cycle_server/config/data/consumed
    echo "PASS: archive producer failure stops startup; corrected retry succeeds ($ownership)."

    printf 'new default\n' > /opt_cycle_server/config/extraction-retry
    chmod 555 /opt/cycle_server/config
    run_startup 2
    grep -qF 'Permission denied' /tmp/startup.log
    test ! -e /opt/cycle_server/config/extraction-retry
    chmod "$mode" /opt/cycle_server/config
    run_startup
    same_contents /opt_cycle_server/config/extraction-retry /opt/cycle_server/config/extraction-retry
    test "$(stat -c '%u:%g:%a' /opt/cycle_server/config)" = "$ownership"
    test ! -e /opt/cycle_server/config/data/consumed
    echo "PASS: archive extraction failure stops startup; corrected retry succeeds ($ownership)."

    mkdir -p /opt/cycle_server/util
    cat > /opt/cycle_server/util/restore.sh <<'EOF'
#!/bin/bash
set -e
IFS= read -r answer
test "$answer" = yes
touch /tmp/restore-reached
EOF
    chmod 755 /opt/cycle_server/util/restore.sh
    touch /opt_cycle_server/data/ads/initial_load.marker
    rm -f /tmp/restore-reached
    run_startup
    grep -qF 'NUM_BACKUPS=0' /tmp/startup.log
    test ! -e /tmp/restore-reached
    test ! -e /opt/cycle_server/data/ads/initial_load.marker
    mkdir -p /opt/cycle_server/data/backups/{backup-001,backup-002}
    run_startup
    grep -qF 'NUM_BACKUPS=2' /tmp/startup.log
    test -f /tmp/restore-reached
    test ! -e /opt/cycle_server/data/ads/initial_load.marker
    rmdir /opt/cycle_server/data/backups/{backup-001,backup-002} /opt/cycle_server/data/backups
    echo "PASS: first-start backup counting and restore selection are unchanged ($ownership)."

    # Empty source directories must not turn an unmatched glob into a copy error.
    for directory in system config work data/ads; do
        find "/opt_cycle_server/$directory" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
        find "/opt/cycle_server/$directory" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
    done
    run_startup
    echo "PASS: initialization, restart, direct ads mount, and empty sources ($ownership)."
done
