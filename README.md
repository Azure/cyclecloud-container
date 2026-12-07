# Deploy Azure CycleCloud on AKS

Build a CycleCloud 8 insiders image, push it to Azure Container Registry (ACR), deploy Azure Kubernetes Service (AKS) with Bicep, and install CycleCloud with Helm.

This walkthrough follows the tested WSL workflow. Run the commands in a **WSL Bash terminal**, with Docker available in WSL. Azure authentication and Docker authentication are separate steps so that Azure CLI does not try to invoke Windows Docker.

Follow this page in order: build and push the image, complete the linked Bicep guide in step 4, then return here to connect to AKS and install CycleCloud. Infrastructure configuration and deployment instructions live only in the Bicep guide.

## 1. Get the repository and check prerequisites

All subsequent commands run from the repository root unless a command explicitly changes directory.

You need:

- Azure CLI authenticated to the appropriate tenant and subscription.
- Docker accessible from WSL.
- An existing ACR, virtual network, CycleCloud workload resource group, and CycleCloud storage account.
- Permissions to deploy resources and assign Azure roles at the relevant scopes; see the [Bicep prerequisites](./bicep/README.md#prerequisites).
- An SSH public key for AKS nodes.
- Linux `kubectl` and Helm available in WSL before installing the application; installation guidance is in step 5.

```bash
az login
az version
docker version
az account set --subscription '<deployment-subscription-name-or-id>'
az account show --query "{Name:name,Id:id}" -o table
```

Confirm that the selected subscription is the one you intend to use before continuing.

## 2. Build the CycleCloud image in WSL

Set these values for the existing ACR where you will push the image. Use this same registry when configuring Bicep in step 4:

```bash
ACR_NAME='<container-registry-name>'
ACR_SUBSCRIPTION_ID='<acr-subscription-id>'
ACR_LOGIN_SERVER=$(az acr show --name "$ACR_NAME" --subscription "$ACR_SUBSCRIPTION_ID" --query loginServer --output tsv)
IMAGE_TAG='<your-alias>-symphony-test'
IMAGE="${ACR_LOGIN_SERVER}/cyclecloud:${IMAGE_TAG}"
```

The build context must be the [CycleCloud 8 Docker directory](./docker/cyclecloud8/). Use the [Ubuntu insiders Dockerfile](./docker/cyclecloud8/Dockerfile.ubuntu.insiders) explicitly:

```bash
cd docker/cyclecloud8
docker build -f Dockerfile.ubuntu.insiders -t "$IMAGE" .
cd ../..
```

This builds an insiders/testing image; it is not a pinned production-release recipe.

To build on AlmaLinux 9 instead, use the [plain Dockerfile](./docker/cyclecloud8/Dockerfile) (`-f Dockerfile`). It installs the stable CycleCloud 8 repository on the latest `almalinux:9` base image.

### Build and test a selected container

From the repository root, use the [build-and-test script](./docker/build-and-test.sh)
to build one variant and run both mount regressions and the full smoke suite:

```bash
bash docker/build-and-test.sh ubuntu
# Other choices: ubuntu-insiders, almalinux
```

The script requires Docker, Bash, and OpenSSL. It uses the correct build context
regardless of the current directory and stops on the first build or test failure.
The built image remains locally as `cyclecloud-build-test:<variant>`; nothing is
pushed to a registry.

### Smoke-test the image before pushing

From the repository root, run the [container smoke test](./docker/cyclecloud8/tests/smoke.sh):

```bash
bash docker/cyclecloud8/tests/smoke.sh "$IMAGE"
```

The standalone tests require Bash, OpenSSL, and an image in Docker or Podman's
local store. They prefer Docker when installed. Choose Podman explicitly for
either test script:

```bash
CONTAINER_ENGINE=podman bash docker/cyclecloud8/tests/smoke.sh "$IMAGE"
CONTAINER_ENGINE=podman bash docker/cyclecloud8/tests/mounts.sh ubuntu:24.04
```

The smoke test runs four disposable containers sequentially using the normal startup script:
one with image-provided directories, then one with empty host folders bind-mounted
at `/opt/cycle_server/{work,config,data}`, then a fresh container mounting
those same populated folders, then an upgraded image on those folders. All volume cases use a read-only root filesystem
and a tmpfs for `/tmp`, plus temporary bind folders for `/opt/cycle_server/logs`,
`/opt/cycle_server/.ssh`, and `/opt/cycle_server/system`, matching the chart's
writable paths (the chart mounts `system` as an `emptyDir`).
The three bind folders are reset before each container.
Each case checks that the
default user and startup process run as `cycle_server` (UID/GID `1169`), waits for
local CLI configuration to be refreshed by that startup, checks CycleCloud's
service status, and requires HTTP 200
from HTTPS `/health_monitor`, the endpoint used by the chart's probes.
It exits nonzero on failure and prints the last 100 startup log lines.

The empty-volume case creates a unique `.cyclecloud-smoke.*` working directory
under the current directory. An isolated root helper container sets ownership of
the three empty folders to `root:1169` with mode `2775`, modeling Kubernetes
group-writable volumes without assuming application-UID ownership; the
application itself still runs as the image's default non-root user. The test
checks mount-root ownership, permissions, and group writability before startup
and after initialization, restart, and upgrade. Temporary volume roots use the
same ownership and permissions.
The test
verifies that startup populates the persistent folders, copies the image's
`system` directory into ephemeral storage, and leaves the mounted directories writable.
Before replacing the container, the test writes a marker in each mounted directory,
removes one image-provided config file, edits another, and stops CycleCloud cleanly.
The existing-volume case repeats the startup and health checks, verifies that all
three markers survived, that the missing config file was restored from the image,
and that the local config edit was not overwritten. The host folders are
retained between these cases and removed only at the end.

A final upgrade case builds a temporary image from the tested one, adding a new
config file, changing an existing config file, and adding a system file in the
image stash, then starts it on the same volumes. It verifies that the new config
file is added, the persisted config file is not overwritten, and `system` comes
from the new image. The temporary image is removed on exit.

On every start, the startup script replaces `system` from the image. Persistent
`config` is seeded when empty; otherwise only files that are missing are added from
the image, and existing files and `config/data` are left untouched.
Population copies directory contents without replaying source-root metadata onto
mounted roots. Datastore initialization also preserves a directly mounted
`data/ads` root.
Config merging aborts startup if either archive creation or extraction fails.
Files copied before a failure may remain; correct the reported source or
destination error and inspect any newly created files for incomplete contents
before restarting to add the remaining missing files. Existing paths are not
repaired automatically because the merge preserves them. This is not an atomic
merge or rollback.

For focused filesystem regressions without starting the CycleCloud service:

```bash
bash docker/cyclecloud8/tests/mounts.sh ubuntu:24.04
```

Use an already-present Linux image with Bash, GNU coreutils, find, tar, and
`setpriv` (for example Ubuntu or AlmaLinux). This isolated, network-disabled test
runs the checked-out startup script with a stub installer on a read-only root
filesystem. It checks root-owned group-writable and application-owned roots,
including a direct `data/ads` mount, hidden and unusual filenames, symlinks,
executables, restart merging, stale-file removal, and empty sources. It also
verifies that archive creation and extraction failures prevent installer
execution, corrected retries succeed, and first-start backup counting and
restore selection remain unchanged.
It is not a full-image service-health test.

The chart invokes the startup script through Bash without modifying image files
at runtime, so it also supports `securityContext.containerSecurityContext.readOnlyRootFilesystem: true`.
The default remains `false`.

The containers have no external network, published ports, or Azure
credentials. Only the disposable test folders are host-mounted.
The installer uses its local `--dryrun` mode and
`--noDefaultAccount`, with a disposable admin password. TLS certificate validation
is disabled only for this isolated container's self-signed certificate, matching
the chart's probes. Containers, anonymous volumes, and test folders are removed
on exit (a root helper removes files owned by the container user).
This is an integration smoke test, not an Azure identity, Kubernetes PVC,
package-vulnerability, or compute-provisioning test.

Startup defaults to a 900-second timeout per case; override it with a second argument:

```bash
bash docker/cyclecloud8/tests/smoke.sh "$IMAGE" 1200
```

## 3. Authenticate WSL Docker and push the image

Do not use plain `az acr login` for this workflow. In a mixed Windows/WSL setup it can try to run Windows Docker. Instead, obtain an ACR token and pass it to the Docker client running in WSL:

```bash
TOKEN=$(az acr login -n "$ACR_NAME" --expose-token --output tsv --query accessToken)

test -n "$TOKEN" && echo "TOKEN OK" || echo "TOKEN FAILED"
```

Continue only if the Azure command succeeded and you see `TOKEN OK`. Do not print or share the token.

```bash
echo "$TOKEN" | docker login "$ACR_LOGIN_SERVER" --username 00000000-0000-0000-0000-000000000000 --password-stdin
```

After Docker reports `Login Succeeded`, push the image:

```bash
docker push "$IMAGE"
```

Keep the exact image reference for the Helm configuration in step 6.

## 4. Configure and deploy AKS with Bicep

Follow the [Bicep deployment guide](./bicep/README.md) in the same WSL terminal.

At the end, the guide asks you to record the deployment outputs and return to the repository root. Then continue with step 5 below.

## 5. Install client tools and connect to AKS

Set the cluster details using the outputs recorded in the Bicep guide:

```bash
AKS_NAME='<aksClusterName-output>'
AKS_RESOURCE_GROUP='<aksResourceGroupName-output>'
```

Check for Linux tools in WSL:

```bash
kubectl version --client
helm version --short
```

If `kubectl` is missing, follow the [Linux installation instructions](https://kubernetes.io/docs/tasks/tools/install-kubectl-linux/). Choose a client version within one minor version of the AKS API server, rather than copying a fixed version from another deployment. You can check the cluster version with:

```bash
az aks show --name "$AKS_NAME" --resource-group "$AKS_RESOURCE_GROUP" --query kubernetesVersion --output tsv
```

For Helm, follow the [official installation instructions](https://helm.sh/docs/intro/install/). On WSL installations with Snap enabled, the tested installation command was:

```bash
sudo snap install helm --classic
helm version --short
```

### Choose the kubeconfig location before retrieving credentials

For a WSL-local kubeconfig:

```bash
export KUBECONFIG="$HOME/.kube/config"
```

Alternatively, to share the Windows kubeconfig as in the tested workflow, use this **instead**, replacing the Windows username:

```bash
export KUBECONFIG='/mnt/c/Users/<windows-username>/.kube/config'
```

Use one location consistently. Get credentials into that file and explicitly select the context:

```bash
az aks get-credentials --name "$AKS_NAME" --resource-group "$AKS_RESOURCE_GROUP" --file "$KUBECONFIG" --context "$AKS_NAME"

kubectl config use-context "$AKS_NAME"
kubectl config current-context
kubectl get nodes
kubectl get pods -A
```

The context must match your intended cluster; it was `cyclecloud-aks` in the tested deployment. Stop if the context is wrong or the API server is unreachable.

If you run Windows Azure CLI from WSL, it may require a Windows-form path for `--file`. Use the equivalent path, such as `C:/Users/<windows-username>/.kube/config`, for that Azure CLI argument while keeping `KUBECONFIG` set to the `/mnt/c/...` path for Linux `kubectl`.

## 6. Configure CycleCloud and its service account

Helm manages [cyclecloud-sa](./charts/cyclecloud/templates/ServiceAccount.yaml) using `azureIdentity.clientID` from your values. Install the chart in `default`, matching the service account and Bicep federated identity subject.

Keep the tracked [chart defaults](./charts/cyclecloud/values.yaml) unchanged. Create `charts/cyclecloud/values.local.yaml` containing only your environment-specific overrides from the table below, using the same nested YAML structure as the defaults (for example, `containerImage` under `cycle`).

Helm merges this file over the chart's base `values.yaml` only when you explicitly pass `-f ./charts/cyclecloud/values.local.yaml`, as shown in step 7. Placing an extra file in the chart directory does not load it automatically. Replacing the existing `values.yaml` changes the defaults rather than creating an override layer.

| Value | Setting |
|-------|---------|
| `azureIdentity.clientID` | Required `workloadIdentityClientId` output recorded in the Bicep guide. |
| `cycle.containerImage` | The exact image pushed in step 3, including registry and tag. Run `printf '%s\n' "$IMAGE"` to display it. |
| `cycle.useWorkloadIdentity` | `true`. |
| `cycle.configureDefaultAccount` | `true` to configure the initial Azure account. |
| `cycle.storage` | CycleCloud storage account name from the infrastructure inputs. |
| `cycle.resourceGroup` | CycleCloud workload resource group, not the AKS node resource group. |
| `cycle.username`, `cycle.password` | Your initial CycleCloud login credentials. |
| `cycle.userPubKey` | Your SSH public key for CycleCloud compute access. |
| `cycle.storage_managed_identity` | Resource ID of the identity used by compute nodes for storage access; do not assume it is the pod workload identity. |
| `resources`, `cycle.webServerMaxHeapSize` | Resource requests, limits, and JVM heap suitable for your nodes. |

The tested small configuration used a 1-CPU / 8-GiB request, a 2-CPU / 8-GiB limit, and a `4096M` heap on a 4-vCPU / 16-GiB node. This is test sizing, not a production recommendation.

> [!WARNING]
> The existing `.gitignore` excludes `values.local.yaml`. Do not force-add it or commit passwords or personal configuration.

## 7. Validate and install the Helm chart

The service defaults to a public `LoadBalancer`. Review network exposure before installing.

```bash
helm lint ./charts/cyclecloud -f ./charts/cyclecloud/values.local.yaml
```

Render the chart and validate it against the cluster:

```bash
set -o pipefail
helm template cyclecloud ./charts/cyclecloud --namespace default -f ./charts/cyclecloud/values.local.yaml | kubectl apply --dry-run=server --validate=strict -f -
```

Both rendering and server validation must succeed. These checks do not prove image availability or runtime Azure permissions.

Install or upgrade:

```bash
helm upgrade --install cyclecloud ./charts/cyclecloud --namespace default -f ./charts/cyclecloud/values.local.yaml
```

## 8. Wait for CycleCloud to become ready

```bash
kubectl get pods,pvc,svc -n default
kubectl rollout status statefulset/cyclecloud -n default --timeout=15m
kubectl get pod cyclecloud-0 -n default
```

Initial startup can take several minutes. The tested deployment progressed from `ContainerCreating` to `0/1 Running`, then reached:

```text
NAME           READY   STATUS    RESTARTS   AGE
cyclecloud-0   1/1     Running   0          4m55s
```

The checkpoint is **`1/1 Running`**, not just `Running`. Also verify that the PVC is `Bound` and the service has an external address:

```bash
kubectl get pvc,svc -n default
```

Open `https://<cyclecloud-service-external-ip>` in your browser and verify that you can sign in with the configured CycleCloud credentials. A default self-signed certificate may trigger a browser warning; confirm the endpoint is yours before proceeding.

If readiness times out or the pod restarts, inspect:

```bash
kubectl describe pod cyclecloud-0 -n default
kubectl logs cyclecloud-0 -n default
kubectl get events -n default --sort-by=.metadata.creationTimestamp
```

Check image-pull errors, PVC provisioning, node capacity, application logs, and workload identity configuration before continuing to scheduler or autoscaling tests. A ready CycleCloud pod alone does not verify compute provisioning permissions or job completion.
