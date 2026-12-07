#!/bin/bash
set -x
set -e

CS_ROOT="/opt/cycle_server"

STASH_ROOT="/opt_cycle_server"

CYCLECLOUD_USERNAME="${CYCLECLOUD_USERNAME:-cc_admin}"
CYCLECLOUD_USER_PUBKEY="${CYCLECLOUD_USER_PUBKEY:-}"
CYCLECLOUD_STORAGE="${CYCLECLOUD_STORAGE:-}"
CYCLECLOUD_RESOURCE_GROUP="${CYCLECLOUD_RESOURCE_GROUP:-}"
CYCLECLOUD_WEBSERVER_MAX_HEAP_SIZE="${CYCLECLOUD_WEBSERVER_MAX_HEAP_SIZE:-8192M}"
CYCLECLOUD_WEBSERVER_PORT="${CYCLECLOUD_WEBSERVER_PORT:-8080}"
CYCLECLOUD_WEBSERVER_SSL_PORT="${CYCLECLOUD_WEBSERVER_SSL_PORT:-8443}"
CYCLECLOUD_WEBSERVER_CLUSTER_PORT="${CYCLECLOUD_WEBSERVER_CLUSTER_PORT:-9443}"
CYCLECLOUD_HOSTNAME="${CYCLECLOUD_HOSTNAME:-}"
CYCLECLOUD_FORCE_DELETE_VMS="${CYCLECLOUD_FORCE_DELETE_VMS:-false}"
CYCLECLOUD_FORCE_DELETE_VMSS="${CYCLECLOUD_FORCE_DELETE_VMSS:-false}"
USE_WORKLOAD_IDENTITY="${USE_WORKLOAD_IDENTITY:-false}"
STORAGE_MANAGED_IDENTITY="${STORAGE_MANAGED_IDENTITY:-}"
GENERATE_CS_CONFIG="${GENERATE_CS_CONFIG:-true}"
DRYRUN="${DRYRUN:-}"
NO_DEFAULT_ACCOUNT="${NO_DEFAULT_ACCOUNT:-}"
ENTRA_ENABLED="${ENTRA_ENABLED:-false}"
ENTRA_TENANT_ID="${ENTRA_TENANT_ID:-}"
ENTRA_CLIENT_ID="${ENTRA_CLIENT_ID:-}"
ENTRA_OBJECT_ID="${ENTRA_OBJECT_ID:-}"
ENTRA_AUTH_ENDPOINT="${ENTRA_AUTH_ENDPOINT:-}"
ENTRA_USERNAME="${ENTRA_USERNAME:-cc-vm-mi}"
ENTRA_UID="${ENTRA_UID:-19000}"

copy_contents() {
    # Copy children, not source/. metadata onto a potentially root-owned mount.
    find "$1" -mindepth 1 -maxdepth 1 -exec cp -a -t "$2" -- {} +
}

for stashed_dir in system config; do
    if [ ! -d "${STASH_ROOT}/${stashed_dir}" ]; then
        echo "Missing stashed CycleCloud ${stashed_dir} directory: ${STASH_ROOT}/${stashed_dir}" >&2
        exit 1
    fi
done

# system/ is image content and is expected on ephemeral storage (emptyDir),
# so it is always replaced from the image to avoid stale or partial copies.
echo "Copying CycleCloud system files from the container image..."
find "${CS_ROOT}/system" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
copy_contents "${STASH_ROOT}/system" "${CS_ROOT}/system"

# config/ may be persistent. Seed it when empty; otherwise add files that are
# new in the image without overwriting existing ones. config/data/ is skipped
# because CycleCloud renames imported files there, so re-adding them would
# re-import stale records on every start.
if [ -z "$(find "${CS_ROOT}/config" -mindepth 1 -maxdepth 1 -print -quit)" ]; then
    echo "Initializing empty CycleCloud config directory from the container image..."
    copy_contents "${STASH_ROOT}/config" "${CS_ROOT}/config"
else
    echo "Adding new CycleCloud config files from the container image..."
    (
        set -o pipefail
        tar -C "${STASH_ROOT}/config" --exclude=./data -cf - . \
            | tar -C "${CS_ROOT}/config" --skip-old-files --strip-components=1 -xpf -
    )
fi


# If CycleCloud data dir is empty (new persistent volume mount) or corrupt
# then copy stashed data dir into place
# (Copy files within the ads/ directory rather than directory itself to allow mounting at ads/)
if [ ! -f "${CS_ROOT}/data/ads/master.logfile" ]; then
    echo "Copying stashed cyclecloud data from container to mounted data disk on first start..."
    mkdir -p "${CS_ROOT}/data/ads"
    find "${CS_ROOT}/data/ads" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
    copy_contents "${STASH_ROOT}/data/ads" "${CS_ROOT}/data/ads"
fi

# Copy locally stashed CycleCloud work dir to mounted work dir (need to retain
# previously deployed jetpack and project versions but ensure the current version is staged)
copy_contents "${STASH_ROOT}/work" "${CS_ROOT}/work"

CLI_HOME="${CS_ROOT}/work/cli-home"
mkdir -p "${CLI_HOME}"
export HOME="${CLI_HOME}"


if [ -f "$CS_ROOT/logs/catalina.err" ]; then

    mv $CS_ROOT/logs/catalina.err $CS_ROOT/logs/catalina.err.1

fi

if [ -f "$CS_ROOT/logs/catalina.out" ]; then

    mv $CS_ROOT/logs/catalina.out $CS_ROOT/logs/catalina.out.1

fi


# If no datastore exists, check if a backup exists and restore
# GOAL: allow mounting ${CS_ROOT}/data to either persistent or ephemeral disk
#       allow independently mounting ${CS_ROOT}/data/backups to a separate persistent volume if desired
# RATIONALE:
# Managed Disk is not currently Zone Redundant, so to achieve Zonal Failover, place backups on slower
#   zone-redundant remote storage such as Azure Files (alternatively find a remote storage option that is 
#   performant enough for the entire ${CS_ROOT}/data directory...)
NUM_BACKUPS=$(ls -d -1 ${CS_ROOT}/data/backups/backup-* 2>/dev/null | wc -l )
NEEDS_RESTORE="false"

# if [ -f ${CS_ROOT}/data/ads/master.logfile ]; then
#     echo "Restarting from valid CycleCloud logfile, no restore required."
#     NEEDS_RESTORE="false"
# elif [ -d ${CS_ROOT}/data/backups ] && [ ${NUM_BACKUPS} -gt 0 ]; then
#     echo "No CycleCloud logfile found.  But backups exist."
#     NEEDS_RESTORE="true"
# else
#     echo "No CycleCloud logfile or backups.  Starting fresh..."
#     NEEDS_RESTORE="false"
# fi

if [ -f "${CS_ROOT}/data/ads/initial_load.marker" ]; then
    echo "CycleCloud data directory still contains ${CS_ROOT}/data/ads/initial_load.marker"
    rm -f ${CS_ROOT}/data/ads/initial_load.marker

    # If this is the first load of the container, then restore if backups available
    if [ -d ${CS_ROOT}/data/backups ] && [ ${NUM_BACKUPS} -gt 0 ]; then
        echo "CycleCloud backups exist."
        NEEDS_RESTORE="true"
    fi
fi

if [ "${NEEDS_RESTORE}" == "true" ]; then
    echo "Will restore CycleCloud from latest backup..."
    echo "yes" | ${CS_ROOT}/util/restore.sh
fi

# Now run or re-run the install script to ensure all accounts are configured.
# CYCLECLOUD_PASSWORD is read from the environment by the install script so it is
# not expanded into the shell trace (set -x).
# options :
#     DRYRUN="--dryrun" for testing
#     NO_DEFAULT_ACCOUNT="--noDefaultAccount" to disable initial Azure account creation
#     CYCLECLOUD_PASSWORD="" to use a randomized password
#     CYCLECLOUD_HOSTNAME="X.X.X.X" to use a specific hostname or IP for clusternode-to-cyclecloud connections
#
# Special case: JVM Options are complex and difficult to pass through arguments.  
# Instead, set them in the environment:
#     CYCLECLOUD_WEBSERVER_JVM_OPTIONS
installer_args=()
if [ -n "$DRYRUN" ]; then
    installer_args+=("$DRYRUN")
fi
if [ -n "$NO_DEFAULT_ACCOUNT" ]; then
    installer_args+=("$NO_DEFAULT_ACCOUNT")
fi

if [ "$USE_WORKLOAD_IDENTITY" == "true" ]; then
    installer_args+=(--useWorkloadIdentity)
else
    installer_args+=(--useManagedIdentity)
fi

if [ "$GENERATE_CS_CONFIG" == "true" ]; then
    installer_args+=(--generateCsConfig)
fi

if [ "$ENTRA_ENABLED" == "true" ]; then
    installer_args+=(--entraEnabled)
fi

installer_args+=(
    "--username=$CYCLECLOUD_USERNAME"
    "--publickey=$CYCLECLOUD_USER_PUBKEY"
    "--storageAccount=$CYCLECLOUD_STORAGE"
    "--resourceGroup=$CYCLECLOUD_RESOURCE_GROUP"
    "--webServerMaxHeapSize=$CYCLECLOUD_WEBSERVER_MAX_HEAP_SIZE"
    "--webServerPort=$CYCLECLOUD_WEBSERVER_PORT"
    "--webServerSslPort=$CYCLECLOUD_WEBSERVER_SSL_PORT"
    "--webServerClusterPort=$CYCLECLOUD_WEBSERVER_CLUSTER_PORT"
    "--webServerHostname=$CYCLECLOUD_HOSTNAME"
    "--storageManagedIdentity=$STORAGE_MANAGED_IDENTITY"
    "--entraTenantId=$ENTRA_TENANT_ID"
    "--entraClientId=$ENTRA_CLIENT_ID"
    "--entraObjectId=$ENTRA_OBJECT_ID"
    "--entraAuthEndpoint=$ENTRA_AUTH_ENDPOINT"
    "--entraUsername=$ENTRA_USERNAME"
    "--entraUID=$ENTRA_UID"
)

python3 /cs-install/scripts/cyclecloud_install.py "${installer_args[@]}"

# Enable force delete if specified
cat <<EOF > ${CS_ROOT}/config/data/force_delete.txt
AdType = "Application.Setting"
Name = "cyclecloud.force_delete.vm"
Value = ${CYCLECLOUD_FORCE_DELETE_VMS}

AdType = "Application.Setting"
Name = "cyclecloud.force_delete.vmss"
Value = ${CYCLECLOUD_FORCE_DELETE_VMSS}

EOF


#keep Container alive permanently
while true
do
  sleep 600
  ${CS_ROOT}/cycle_server status || exit
done
