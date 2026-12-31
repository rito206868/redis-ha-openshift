# Redis HA package: Kubernetes and OpenShift

Redis (1 master, 2 replicas, Sentinel, HAProxy), a Spring Boot demo app in its own namespace, and an
end-to-end test that includes failover. The same manifests and playbooks run on both platforms; only the
inventory file differs.

## Quick start

Needs only [Podman](https://podman.io) (rootful on Linux: run as root), about 6 GB of free memory and internet access. Everything else runs
in containers. On Windows also PowerShell 7.

| | Windows | Linux, macOS |
|---|---|---|
| Create a cluster and deploy everything | `.\local.ps1 up` | `./local.sh up` |
| Test it, including failover | `.\local.ps1 test` | `./local.sh test` |
| Remove everything | `.\local.ps1 down` | `./local.sh down` |

Then open http://localhost:18080. For a real cluster see [OpenShift](#openshift) or [Vanilla Kubernetes](#vanilla-kubernetes).
To use only Redis, without the app, tests or Ansible, take the `redis-ocp/` folder and follow its README.

## How it works

![Architecture: the app connects to one Service, HAProxy sends all traffic to the Redis master, which copies to two replicas](docs/architecture.png)

- The app only knows one address. HAProxy finds out every second which Redis is the master and sends all traffic there.
- The master copies its data to two replicas. The three Redis pods run on three different nodes.
- Three Sentinels watch the master. If two agree that it is down, they promote a replica:

![Failover: Sentinels detect a failed master after 5 seconds, promote a replica, and HAProxy switches to it](docs/failover.png)

## How it is deployed

![Deployment: a local script or the DevOps team prepares the cluster and images, then the same Ansible playbook deploys Redis and the app](docs/deployment.png)

| Tool | Its job | Used on |
|---|---|---|
| Podman | Builds the images; runs the local cluster's nodes and the toolbox | Local; on OpenShift only to build the app images |
| kind | Creates a Kubernetes cluster out of Podman containers | Local only |
| Ansible | Deploys, tests and removes Redis and the app | Both |
| Kustomize (part of `kubectl` and `oc`) | Combines the YAML files with the settings Ansible filled in | Both |

Ansible has one playbook per task:

| Task | Local command | Playbook |
|---|---|---|
| Deploy | `up` or `deploy` | `ansible/deploy.yml` |
| Test | `test` | `ansible/test.yml`, which runs `tests/e2e.sh` |
| Remove | `undeploy` | `ansible/destroy.yml` |

Locally you never call Ansible yourself: the script runs it inside the toolbox container, so it need not be installed.
`down` does not use Ansible; it deletes the whole local cluster.

The images are made from the Mermaid files next to them in `docs/`.

## What is in here

| Path | What |
|---|---|
| `redis-ocp/` | The Redis manifests. Design, operations and restore: [redis-ocp/README.md](redis-ocp/README.md) |
| `app/` | Spring Boot app, JUnit tests, `Containerfile` |
| `deploy/` | App manifests, plus the OpenShift Route |
| `ansible/` | `deploy.yml`, `test.yml`, `destroy.yml`, and one inventory per platform |
| `tests/e2e.sh` | The end-to-end test |
| `local.ps1`, `local.sh` | One-command local environment on Podman |
| `build/`, `reports/`, `.local/` | Generated, ignored by git. `.local/` holds cluster admin credentials |

## OpenShift

You need `oc`, `ansible-core`, `bash`, `curl` and `jq` (or build `toolbox/Containerfile` and add `oc`), a login that may
create namespaces, 3 schedulable workers, and the storage classes named in the inventory.

1. **Mirror the Redis images**: see [redis-ocp/README.md](redis-ocp/README.md), section 1.
2. **Build and push the app images** on a connected host (unit tests run during the build):

       podman build --target app   -t REGISTRY/redis-demo/redis-demo-app:1.0.0   app
       podman build --target tests -t REGISTRY/redis-demo/redis-demo-tests:1.0.0 app
       podman push REGISTRY/redis-demo/redis-demo-app:1.0.0
       podman push REGISTRY/redis-demo/redis-demo-tests:1.0.0

3. **Edit `ansible/inventories/openshift.yml`**: registry, storage classes, sizes. It is the only file to edit.
4. **Run**, naming the cluster explicitly. The playbooks never use the current context on their own.

       export ANSIBLE_CONFIG=ansible/ansible.cfg
       CTX=$(oc config current-context); echo "$CTX"      # is this the cluster you mean?
       ansible-playbook -i ansible/inventories/openshift.yml ansible/deploy.yml  -e kube_context="$CTX"
       ansible-playbook -i ansible/inventories/openshift.yml ansible/test.yml    -e kube_context="$CTX"
       ansible-playbook -i ansible/inventories/openshift.yml ansible/destroy.yml -e kube_context="$CTX" -e confirm_destroy=yes

`test.yml` deletes and freezes the Redis master: do not run it against a Redis in real use.
`destroy.yml` deletes both namespaces **with all data and backups**.
Deploy and destroy refuse to touch a `redis-prod` or `redis-demo` namespace that this package did not create.

**The demo app has no login.** On OpenShift its Route makes it reachable by anyone who can reach the router. Remove it after testing.

## Vanilla Kubernetes

Copy `ansible/inventories/local.yml` and set the images, storage classes and `kube_context`. Keep `pod_uid`: unlike
OpenShift, Kubernetes does not assign a user ID, and the HAProxy image will not start without one.

## Local (Podman)

On Linux and macOS use `./local.sh` with the same commands.

    .\local.ps1 up         # cluster + images + deploy; then open http://localhost:18080
    .\local.ps1 test       # end-to-end test
    .\local.ps1 deploy     # after a change
    .\local.ps1 status
    .\local.ps1 undeploy   # remove Redis and the app, keep the cluster
    .\local.ps1 down       # delete the cluster (-StopMachine also stops Podman; Windows only)

To use kubectl yourself:

    $env:KUBECONFIG = "$PWD\.local\kubeconfig"      # Linux, macOS: export KUBECONFIG=$PWD/.local/kubeconfig
    kubectl --context kind-redis-lab get pods -A

After a reboot run `up` again: it starts the stopped cluster and keeps the data.

If Podman does not answer after a reboot: `podman machine stop; podman machine start`

If image pulls time out while a VPN is connected:
`podman machine stop; podman machine set --user-mode-networking=true; podman machine start`

Local differences from OpenShift: backups use a single-node volume (kind has no RWX storage), memory is smaller, and
monitoring is off. The random user ID and the restricted pod security rules of OpenShift are imitated.

## Demo app API

| Request | Does |
|---|---|
| `POST /api/messages` `{"sender":"me","text":"hi"}` | Publish: stored in a Redis Stream and broadcast on Pub/Sub |
| `GET /api/messages?limit=50` | Published messages |
| `GET /api/messages/consumed?limit=50` | Consumed messages, and which pod consumed each |
| `GET /api/messages/live` | Live feed (server-sent events) |
| `GET /api/redis` | The Redis server the app is connected to |
| `/` | Web page showing all of this |

During a failover the API answers `503` for some seconds; clients should retry.

Two Lettuce settings in `RedisConfig.java` are worth copying to real applications: reconnect every 500 ms (the default
backs off up to 30 s) and reject commands while disconnected.

## What the test covers

Topology and quorum, replication, authentication and ACLs, network policy, the JUnit tests (run as a Job in the app
namespace), publish/consume, failover by deleting the master, failover with a hung master, loss of a proxy pod, and a
backup. Limits can be set with environment variables: `MAX_OUTAGE` (45 s) and `MAX_LOST` (20 writes).

## Status and known limits

- **Not yet run on a real OpenShift cluster.** Tested on Kubernetes 1.34 (kind) with OpenShift-like restrictions. What was
  tested, the results, and what to check first on OpenShift: [redis-ocp/README.md, section 14](redis-ocp/README.md#14-test-status-and-known-limits).
- The Ansible playbooks were only run on Kubernetes. The app's Route has never been applied to a cluster.
- Use this Redis as a cache: a failover, node drain or rolling update can lose the last acknowledged writes.
- Provided as is, without support.
