# Redis HA on air-gapped OpenShift

Contents:
1. [What you get](#1-what-you-get) - 2. [Requirements](#2-requirements) - 3. [Mirror the images](#3-mirror-the-images) -
4. [Set your values](#4-set-your-values) - 5. [Deploy](#5-deploy) - 6. [Verify](#6-verify) -
7. [Test failover](#7-test-failover) - 8. [Connect an application](#8-connect-an-application) -
9. [Monitoring](#9-monitoring) - 10. [Backup and restore](#10-backup-and-restore) - 11. [Operations](#11-operations) -
12. [Troubleshooting](#12-troubleshooting) - 13. [Uninstall](#13-uninstall) - 14. [Test status and known limits](#14-test-status-and-known-limits)

Run all commands in **bash**, from the folder that holds this file. Use one terminal throughout: later steps reuse
variables and functions set in earlier ones.

## 1. What you get

    application --> Service redis:6379 --> redis-proxy (2 HAProxy pods) --> current master
                                                                              |  replication
                                                                          2 replicas

- **StatefulSet `redis`**: 3 pods on 3 different nodes, 1 master and 2 replicas. Each pod also runs a Sentinel (2 of 3
  must agree to fail over) and a metrics exporter. Each pod has its own RWO volume.
- **Deployment `redis-proxy`**: 2 HAProxy pods that check every second which Redis is the master and send all traffic there.
- **CronJob `redis-backup`**: every 6 hours, onto the shared RWX volume `redis-shared-backup`; keeps the newest 28.
  Live data is never on that volume.
- NetworkPolicies, PodDisruptionBudgets, a ServiceMonitor and alert rules.

**Application endpoint:** `redis.redis-prod.svc:6379`, user `app`, password required, no TLS. Reads and writes both go
to the master.

Replication is asynchronous, so a failover can lose the last writes. **Use this as a cache, not as a system of record.**

| File | Contents |
|---|---|
| `kustomization.yaml` | List of files, and the image locations |
| `00-namespace.yaml` | Namespace `redis-prod`, ServiceAccount |
| `01-config.yaml` | Redis and Sentinel configuration, probes, shutdown handover |
| `02-services.yaml` | `redis` (for applications) and `redis-headless` (internal) |
| `03-backup-pvc.yaml` | Shared backup volume |
| `04-statefulset.yaml` | Redis, Sentinel, exporter |
| `05-proxy.yaml` | HAProxy and its configuration |
| `06-resilience.yaml` | PodDisruptionBudgets, NetworkPolicies |
| `07-backup-cronjob.yaml` | Backup |
| `08-monitoring.yaml` | ServiceMonitor, alert rules |
| `app-connection.yaml` | Connection settings, for the application's namespace. Applied separately |
| `connection-check.yaml` | Tests the connection from the application's namespace. Applied separately |
| `restore-pod.yaml` | Used only for a restore |
| `imageset-config.yaml` | Used only for mirroring; not applied to the cluster |

The namespace name `redis-prod` is written into several files. Keep it.

## 2. Requirements

| Need | Check |
|---|---|
| Logged in to the right cluster | `oc whoami --show-server` |
| Permission to create the objects | `oc auth can-i create namespaces` and the loop below |
| 3 or more schedulable workers, each with 0.7 CPU and 4.5 GiB of memory unreserved | `oc get nodes -l node-role.kubernetes.io/worker` and `oc describe nodes \| grep -A8 'Allocated resources'` |
| A block StorageClass (RWO) and a file StorageClass (RWX) | `oc get storageclass` |
| Storage: 3 x 20 GiB block, 100 GiB file | ask the storage team |
| User workload monitoring, or see [Monitoring](#9-monitoring) | `oc -n openshift-user-workload-monitoring get pods` lists running pods |
| The application's namespace exists | `oc get namespace <name>` |
| The cluster can pull from the mirror registry | see step 3 |

    # every line must say "yes"
    for r in serviceaccounts configmaps secrets services persistentvolumeclaims statefulsets.apps deployments.apps \
             cronjobs.batch poddisruptionbudgets.policy networkpolicies.networking.k8s.io \
             servicemonitors.monitoring.coreos.com prometheusrules.monitoring.coreos.com; do
      printf '%-50s %s\n' "$r" "$(oc auth can-i create "$r" -n redis-prod)"
    done

No cluster-wide permissions or special SCC are needed. The pods run under the default `restricted-v2` SCC, with the user
ID that OpenShift assigns. Do not add a `runAsUser`.

If the namespace has a ResourceQuota that covers CPU limits, add CPU limits to the containers; none are set.

## 3. Mirror the images

`registry.redhat.io` needs a Red Hat login (`podman login registry.redhat.io`) on the connected host.

On a host with internet access:

    oc mirror -c imageset-config.yaml file://mirror-out --v2

Copy `mirror-out` and `imageset-config.yaml` to the disconnected side. Then, using your registry's address:

    oc mirror -c imageset-config.yaml --from file://mirror-out docker://mirror.example.local:8443 --v2

The three images must end up at these paths. If your registry adds a prefix or project, include it in `MIRROR` in step 4.

| Image | Path in the mirror |
|---|---|
| `registry.redhat.io/rhel9/redis-7:latest` | `rhel9/redis-7:latest` |
| `docker.io/library/haproxy:2.8-alpine` | `library/haproxy:2.8-alpine` |
| `quay.io/oliver006/redis_exporter:v1.62.0` | `oliver006/redis_exporter:v1.62.0` |

**Pull access.** The nodes must trust the registry's CA and have its credentials, normally through the cluster-wide pull
secret. If it is not there, add it to this namespace after step 5a:

    oc -n redis-prod create secret docker-registry mirror-pull \
      --docker-server=<registry> --docker-username=<user> --docker-password=<password>
    oc -n redis-prod secrets link redis mirror-pull --for=pull

**Recommended:** pin the images, so that a changed `latest` tag cannot alter a running system. In `kustomization.yaml`
replace each `newTag:` line with `digest: sha256:...`.

## 4. Set your values

Set these four, then run the block once. It changes the files in this folder.

    MIRROR=mirror.example.local:8443          # registry, plus prefix if any, without a trailing slash
    BLOCK_SC=ocs-storagecluster-ceph-rbd      # RWO StorageClass
    FILE_SC=ocs-storagecluster-cephfs         # RWX StorageClass
    APP_NS=my-app                             # existing namespace of the application that uses Redis

    # does nothing if a variable is empty, for example in a new terminal
    [ -n "$MIRROR" ] && [ -n "$BLOCK_SC" ] && [ -n "$FILE_SC" ] && [ -n "$APP_NS" ] &&
    sed -i "s#mirror.example.local:8443#$MIRROR#g"     kustomization.yaml restore-pod.yaml connection-check.yaml &&
    sed -i "s#ocs-storagecluster-ceph-rbd#$BLOCK_SC#g" 04-statefulset.yaml restore-pod.yaml &&
    sed -i "s#ocs-storagecluster-cephfs#$FILE_SC#g"    03-backup-pvc.yaml &&
    sed -i "s#my-app#$APP_NS#g"                        06-resilience.yaml app-connection.yaml connection-check.yaml &&
    echo "values set"

Check the result before touching the cluster:

    oc kustomize . | grep -E 'image:|storageClassName:|metadata.name:'

Expect six image lines that all start with your registry, two storage classes, and your application's namespace
next to `openshift-user-workload-monitoring`.

Optional:

| Change | Where |
|---|---|
| Memory: `maxmemory` (2gb) and the container memory (4Gi). Raise both together; keep the container at twice `maxmemory` | `01-config.yaml`, `04-statefulset.yaml` |
| Volume size (20Gi). Cannot be changed later without recreating the StatefulSet | `04-statefulset.yaml`, `restore-pod.yaml` |
| More than one application namespace: repeat the `namespaceSelector` entry | `06-resilience.yaml` |

## 5. Deploy

**a. Namespace and passwords.** Passwords are generated here and never stored in a file. Use hex only: no spaces or quotes.

    oc apply -f 00-namespace.yaml
    APP_PW=$(openssl rand -hex 32)
    oc -n redis-prod create secret generic redis-auth \
      --from-literal=admin-password=$(openssl rand -hex 32) --from-literal=app-password=$APP_PW
    oc -n $APP_NS create secret generic redis-app-auth --from-literal=password=$APP_PW

**b. Everything else.**

    oc apply -k .
    oc apply -f app-connection.yaml

**c. Wait.** The first start takes a few minutes while images are pulled and volumes are created.

    oc -n redis-prod rollout status statefulset/redis --timeout=10m
    oc -n redis-prod rollout status deployment/redis-proxy --timeout=5m

## 6. Verify

    # 3 redis pods "3/3 Running" on 3 different nodes, 2 redis-proxy pods "1/1 Running"
    oc -n redis-prod get pods -o wide

    # Bound. The backup volume may stay Pending until the first backup if its class uses WaitForFirstConsumer
    oc -n redis-prod get pvc

    # OpenShift only: restricted-v2 (or a newer restricted SCC)
    oc -n redis-prod get pod redis-0 -o jsonpath='{.metadata.annotations.openshift\.io/scc}{"\n"}'

    # exactly one "master", two "slave"
    roles() { for i in 0 1 2; do echo "redis-$i $(oc -n redis-prod exec redis-$i -c redis -- redis-cli role | head -1)"; done; }
    roles

    # "OK 3 usable Sentinels..."
    oc -n redis-prod exec redis-0 -c redis -- redis-cli -p 26379 sentinel ckquorum mymaster

Now the application endpoint. The NetworkPolicy only admits the application's namespace, so this check runs there, with the
same settings and password as the application. Expect `OK` and `PASSED`:

    check() {
      oc delete -f connection-check.yaml --ignore-not-found
      oc apply -f connection-check.yaml
      for _ in $(seq 60); do
        case "$(oc get -f connection-check.yaml -o jsonpath='{.status.phase}')" in Succeeded|Failed) break;; esac; sleep 2
      done
      oc -n $APP_NS logs redis-check
      oc delete -f connection-check.yaml
    }
    check

    # the same value three times: replication works
    for i in 0 1 2; do oc -n redis-prod exec redis-$i -c redis -- redis-cli get redis-check; done

If the check does not pass, do not go live: applications will not either. See [Troubleshooting](#12-troubleshooting).

## 7. Test failover

Do this before going live, not on a system in use.

    roles
    MASTER=$(roles | awk '$2=="master"{print $1}'); echo "deleting $MASTER"
    oc -n redis-prod delete pod $MASTER
    sleep 20; roles

Expect a different pod to be master, and the deleted pod to return as a replica. Then run
`check` again.
Applications see errors for about 10-20 seconds and must retry.

To imitate a hung master instead (it recovers by itself):

    MASTER=$(roles | awk '$2=="master"{print $1}')
    oc -n redis-prod exec $MASTER -c redis -- redis-cli client pause 25000 all
    sleep 40; roles

## 8. Connect an application

Step 5 created the ConfigMap `redis-client` and the Secret `redis-app-auth` in the application's namespace. For Spring
Boot 3, add to the container in its Deployment:

    envFrom:
      - configMapRef: {name: redis-client}
    env:
      - name: SPRING_DATA_REDIS_PASSWORD
        valueFrom: {secretKeyRef: {name: redis-app-auth, key: password}}

What the application must handle:
- **Errors for about 10-20 seconds during a failover.** Retry, or carry on without the cache.
- **Reconnecting quickly.** Lettuce (Spring's default client) backs off up to 30 seconds. Set a constant delay:
  `ClientResources.builder().reconnectDelay(Delay.constant(Duration.ofMillis(500)))`
- **Denied commands.** User `app` cannot run commands Redis calls dangerous, such as `KEYS`, `FLUSHALL` and `CONFIG`.
  Use `SCAN` instead of `KEYS`.
- **Eviction.** When memory is full, the least recently used keys are removed, including keys without an expiry.

**Sentinel-aware clients** can bypass the proxy: master name `mymaster`, nodes
`redis-{0,1,2}.redis-headless.redis-prod.svc:26379`, user `app` with the same password for Redis and Sentinel. Also admit
the application's namespace to ports 6379 and 26379 in the `redis-internal` NetworkPolicy.

## 9. Monitoring

Needs user workload monitoring. A cluster administrator enables it with `enableUserWorkload: true` under `config.yaml` in
the ConfigMap `cluster-monitoring-config`, namespace `openshift-monitoring`. **If that ConfigMap already exists, edit it;
do not replace it.** If you do not use it, remove `08-monitoring.yaml` from `kustomization.yaml` before deploying.

Check in the console under Observe > Metrics: `redis_up{namespace="redis-prod"}` should show three series with value 1.

| Alert | Meaning |
|---|---|
| `RedisDown` | A Redis does not answer |
| `RedisNoSingleMaster` | No master, or more than one, for 2 minutes |
| `RedisReplicasMissing` | Fewer than 2 replicas for 5 minutes |
| `RedisMemoryHigh` | Above 90% of `maxmemory` for 10 minutes |

Nobody is notified until Alertmanager has a receiver for these alerts.

## 10. Backup and restore

**Back up now**, and list the backups:

    oc -n redis-prod create job backup-now --from=cronjob/redis-backup
    oc -n redis-prod wait --for=condition=Complete job/backup-now --timeout=10m
    oc -n redis-prod logs job/backup-now
    oc -n redis-prod delete job backup-now

**Restore.** This **replaces all current data** and takes Redis offline. Rehearse it before going live.

    # 1. pick a file name from the list above, without the path
    FILE=redis-YYYYMMDD-HHMMSS.rdb

    # 2. stop Redis, delete the current data
    oc -n redis-prod scale statefulset/redis --replicas=0
    oc -n redis-prod wait --for=delete pod -l app=redis --timeout=3m
    oc -n redis-prod delete pvc data-redis-0 data-redis-1 data-redis-2

    # 3. copy the backup onto a new volume for redis-0
    sed "s/redis-YYYYMMDD-HHMMSS.rdb/$FILE/" restore-pod.yaml | oc apply -f -
    oc -n redis-prod wait --for=jsonpath='{.status.phase}'=Succeeded pod/redis-restore --timeout=10m
    oc -n redis-prod delete pod redis-restore

    # 4. start Redis; redis-0 loads the file and becomes master
    oc -n redis-prod scale statefulset/redis --replicas=3
    oc -n redis-prod rollout status statefulset/redis --timeout=10m
    oc -n redis-prod exec redis-0 -c redis -- redis-cli dbsize

    # 5. REQUIRED: turn the append-only file back on
    oc -n redis-prod exec redis-0 -c redis -- redis-cli config set appendonly yes
    oc -n redis-prod exec redis-0 -c redis -- redis-cli config rewrite

Do step 5 at once. Until then a restart of `redis-0` can bring it back **empty**, and the replicas would copy that.
If step 3 does not reach `Succeeded`, stop there and check the file name with `oc -n redis-prod logs redis-restore`.

## 11. Operations

- **Changed `05-proxy.yaml`:** `oc apply -k .`, then `oc -n redis-prod rollout restart deployment/redis-proxy`.
- **Changed `redis.conf` in `01-config.yaml`:** `oc apply -k .`, then `oc -n redis-prod rollout restart statefulset/redis`.
  Pods restart one at a time, with one or more failovers.
- **New image:** change it in `kustomization.yaml`, then `oc apply -k .`.
- **Draining a node** is safe: a PodDisruptionBudget allows one Redis pod down at a time. With only 3 workers, the evicted
  pod stays Pending until a third node is available again.
- **A lost node:** Redis fails over by itself. Some connections can time out for about 40 seconds, until OpenShift marks the
  node NotReady and stops using the proxy pod on it. The lost pod is not recreated elsewhere until the node returns or is
  deleted (`oc delete node`), because its volume may still be attached there.
- **Passwords and Sentinel settings** are written to `/data/sentinel.conf` once, at first start. To change them, plan an
  outage: scale to 0, remove `sentinel.conf` from each volume, change the secrets in both namespaces, scale to 3. This
  forgets which pod was master, so first make `redis-0` the master and check that it has the latest data.

## 12. Troubleshooting

Start with `oc -n redis-prod get pods,pvc` and `oc -n redis-prod get events --sort-by=.lastTimestamp | tail -20`.

| Symptom | Likely cause |
|---|---|
| `ImagePullBackOff` | Wrong registry or path in `kustomization.yaml`; or missing credentials or CA (step 3) |
| Redis pod `Pending` | Fewer than 3 workers free (each pod needs its own node and 4.5 GiB), or its volume is not bound |
| PVC `Pending` | Wrong StorageClass name (step 4), or the class cannot do RWX |
| No pods at all | `oc -n redis-prod describe statefulset redis`: a quota or SCC rejected them |
| `CreateContainerConfigError` | Secret `redis-auth` is missing (step 5a) |
| Application **times out** | Its namespace is not the one in `06-resilience.yaml` |
| Application is **disconnected at once** | The proxy sees no master: run `roles`. If there is one, check `oc -n redis-prod logs deployment/redis-proxy` |
| `WRONGPASS` | The passwords in `redis-auth` and `redis-app-auth` differ |
| `NOAUTH` | The application does not send its password |
| `NOPERM` | The command is not allowed for user `app` (section 8) |
| `NOREPLICAS` on writes | The master has no working replica and refuses writes to protect data |
| `READONLY` | The client talks to a replica: use the `redis` Service, not a pod |
| `no matches for kind "ServiceMonitor"` | Remove `08-monitoring.yaml` from `kustomization.yaml` |

## 13. Uninstall

**Deletes all Redis data and all backups:**

    oc delete namespace redis-prod
    oc -n $APP_NS delete configmap/redis-client secret/redis-app-auth

## 14. Test status and known limits

**Not yet run on a real OpenShift cluster.** On 2026-12-31 the commands in this README were rehearsed on Kubernetes 1.34 (kind)
set up to resemble OpenShift: a registry answering as `mirror.example.local:8443`, StorageClasses with the OpenShift
Data Foundation names, a random user ID with the `restricted` pod security level, and the monitoring object types.

| Rehearsed | Result |
|---|---|
| Deploy, connection check, uninstall | Works |
| Master pod deleted | New master; 11-17 s without writes; 4-5 of about 40 acknowledged writes lost |
| Master hangs | New master; 8-9 s without writes; none of 99 acknowledged writes lost |
| Node drained | 6 s without writes; heals after uncordon |
| Rolling restart | 7 s without writes |
| Node with the master lost | 17 s without writes, some connections time out for about 35 s; heals when the node returns |
| Backup and restore, then a restart | Data intact (tiny data set) |
| Alert `RedisNoSingleMaster` | Fires for no master and for two masters |

**Check these first on OpenShift**, because the rehearsal could not:
1. The image `registry.redhat.io/rhel9/redis-7`. The rehearsal used `quay.io/sclorg/redis-7-c9s`, the community build.
2. `oc mirror`, the registry's CA and pull credentials.
3. The real SCC, storage classes and network plugin. In the rehearsal the RWX backup volume lived on one node.
4. Prometheus collecting the metrics and Alertmanager delivering the alerts.
5. Load and data size: nothing was tested under load or with gigabytes of data.

**Known limits:** no TLS; asynchronous replication, so planned restarts and node drains can lose a few acknowledged writes too;
all reads go to the master.
