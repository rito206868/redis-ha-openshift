#!/bin/bash
# End-to-end test of Redis HA and the demo app. Works on Kubernetes and OpenShift.
# Disruptive: it deletes and freezes the Redis master. Needs bash, curl, jq and kubectl/oc.
set -uo pipefail
KUBE=${KUBE:-kubectl}
KUBE_CONTEXT=${KUBE_CONTEXT:?name the kube context explicitly}
REDIS_NS=${REDIS_NS:-redis-prod}
APP_NS=${APP_NS:-redis-demo}
TESTS_IMAGE=${TESTS_IMAGE:?image with the JUnit integration tests}
POD_UID=${POD_UID:-0}
REPORT_DIR=${REPORT_DIR:-reports}
MAX_OUTAGE=${MAX_OUTAGE:-45}   # seconds without a successful write, per failover
MAX_LOST=${MAX_LOST:-20}       # acknowledged writes lost, per failover (replication is asynchronous)
PORT=${PORT:-28080}
API=http://127.0.0.1:$PORT/api

RUN=$(date +%Y%m%d-%H%M%S)
mkdir -p "$REPORT_DIR"
exec > >(tee "$REPORT_DIR/e2e-$RUN.log") 2>&1
TMP=$(mktemp -d)
PASSED=0; FAILED=0

k()      { "$KUBE" --context "$KUBE_CONTEXT" "$@"; }
rcli()   { local pod=$1; shift; k -n "$REDIS_NS" exec "$pod" -c redis -- timeout 10 redis-cli "$@" 2>/dev/null; }
pass()   { PASSED=$((PASSED+1)); echo "  PASS  $*"; }
fail()   { FAILED=$((FAILED+1)); echo "  FAIL  $*"; }
check()  { local name=$1; shift; if "$@"; then pass "$name"; else fail "$name"; fi; }
section(){ echo; echo "== $* ($(date +%T))"; }
# retry <seconds> <command...>
retry()  { local end=$((SECONDS+$1)); shift; until "$@"; do ((SECONDS<end)) || return 1; sleep 1; done; }

masters() { for i in 0 1 2; do [[ "$(rcli redis-$i role | head -1)" == master ]] && echo "redis-$i"; done; }
one_master_two_replicas() {
  local m; m=$(masters)
  [[ $(wc -w <<<"$m") == 1 ]] && [[ "$(rcli "$m" info replication)" == *connected_slaves:2* ]]
}
sentinels_agree() {
  local want got i; want=$(masters)
  for i in 0 1 2; do
    got=$(rcli redis-$i -p 26379 sentinel get-master-addr-by-name mymaster | head -1)
    [[ -n "$want" && "$got" == "$want".* ]] || return 1
    [[ "$(rcli redis-$i -p 26379 sentinel ckquorum mymaster)" == OK* ]] || return 1
  done
}
all_ready() {
  [[ "$(k -n "$REDIS_NS" get sts redis -o jsonpath='{.status.readyReplicas}')" == 3 ]] &&
  [[ "$(k -n "$REDIS_NS" get deploy redis-proxy -o jsonpath='{.status.readyReplicas}')" == 2 ]]
}
publish()  { curl -s -m 8 -H 'Content-Type: application/json' -d "{\"sender\":\"e2e\",\"text\":\"$1\"}" "$API/messages"; }
consumed() { curl -s -m 15 "$API/messages/consumed?limit=10000"; }
stored()   { curl -s -m 15 "$API/messages?limit=10000"; }

forward() {   # keep a tunnel to the app open for the whole run
  while :; do k -n "$APP_NS" port-forward svc/redis-demo-app "$PORT:8080" >/dev/null 2>&1; sleep 1; done
}
cleanup() {
  touch "$TMP/stop"
  [[ -n "${FWD:-}" ]] && { pkill -P "$FWD"; kill "$FWD"; } 2>/dev/null
  k -n "$REDIS_NS" delete pod/e2e-stranger job/e2e-backup --ignore-not-found --wait=false >/dev/null 2>&1
  k -n "$APP_NS" delete job/e2e-junit pod/e2e-client --ignore-not-found --wait=false >/dev/null 2>&1
  rm -rf "$TMP"
}
trap cleanup EXIT

# One write every ~0.2s. Log lines: <epoch ms> <message id, or "-" if it failed>
writer() {
  local id
  while [[ ! -f "$TMP/stop" ]]; do
    id=$(publish "$1" | jq -r '.id // empty' 2>/dev/null)
    echo "$(date +%s%3N) ${id:--}" >> "$TMP/$1"
    sleep 0.2
  done
}
writes_ok_after() { awk -v t="$2" '$1>t && $2!="-"{n++} END{exit !(n>=10)}' "$TMP/$1"; }

# failover <name> <function that breaks the master>
failover() {
  local name=$1 break_it=$2 old new w outage lost unread acked
  rm -f "$TMP/stop"
  old=$(masters)
  writer "$name" & w=$!
  sleep 5
  echo "  breaking master $old"
  "$break_it" "$old"
  changed() { new=$(masters); [[ $(wc -w <<<"$new") == 1 && "$new" != "$old" ]]; }
  if retry 60 changed; then pass "$name: new master elected ($old -> $new)"; else fail "$name: no new master (now: ${new:-none})"; fi
  check "$name: writes work again" retry 60 writes_ok_after "$name" "$(date +%s%3N)"
  touch "$TMP/stop"; wait "$w"

  outage=$(awk '$2!="-"{if(p&&$1-p>m)m=$1-p; p=$1} END{print int(m)}' "$TMP/$name")
  echo "  longest gap between successful writes: ${outage} ms; failed requests: $(grep -c ' -$' "$TMP/$name")"
  check "$name: outage below ${MAX_OUTAGE}s" test "$outage" -le $((MAX_OUTAGE*1000))
  check "$name: cluster heals to 1 master + 2 replicas" retry 150 one_master_two_replicas
  check "$name: all pods ready" retry 150 all_ready
  check "$name: sentinels agree" retry 60 sentinels_agree

  awk '$2!="-"{print $2}' "$TMP/$name" | sort -u > "$TMP/acked"; acked=$(wc -l < "$TMP/acked")
  # Stored = still in the stream. Everything stored must be consumed; what is not stored was lost by Redis.
  count_unread() {
    stored | jq -r '.[].id' | sort -u > "$TMP/stored"
    consumed | jq -r '.[].message.id' | sort -u > "$TMP/seen"
    lost=$(comm -23 "$TMP/acked" "$TMP/stored" | wc -l)
    unread=$(comm -12 "$TMP/acked" "$TMP/stored" | comm -23 - "$TMP/seen" | wc -l)
    [[ -s "$TMP/stored" && $unread == 0 ]]
  }
  check "$name: every stored message is consumed" retry 40 count_unread
  echo "  acknowledged writes: $acked, lost by Redis: $lost"
  check "$name: at most $MAX_LOST acknowledged writes lost" test "$lost" -le "$MAX_LOST"
}
delete_master() { k -n "$REDIS_NS" delete pod "$1" --wait=false >/dev/null; }
# A hung process: Redis stops answering but its connections stay open. The pod is not restarted.
freeze_master() { rcli "$1" client pause 25000 all >/dev/null; }

echo "Redis end-to-end test $RUN on context $KUBE_CONTEXT"

section "1. Topology"
check "all pods ready" retry 120 all_ready
check "1 master + 2 replicas" retry 60 one_master_two_replicas
check "all 3 sentinels agree and have quorum" retry 30 sentinels_agree
nodes=$(k -n "$REDIS_NS" get pods -l app=redis -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort -u | wc -l)
check "redis pods run on 3 different nodes" test "$nodes" == 3
if ((FAILED)); then echo "Unhealthy before the test began; stopping."; exit 1; fi

uid_line=""; [[ "$POD_UID" != 0 ]] && uid_line="runAsUser: $POD_UID"
redis_image=$(k -n "$REDIS_NS" get sts redis -o jsonpath='{.spec.template.spec.containers[0].image}')
# probe <name> <namespace> [extra env YAML]: an idle pod with redis-cli in it
probe() {
  k -n "$2" delete pod "$1" --ignore-not-found >/dev/null
  k -n "$2" apply -f - >/dev/null <<Y
apiVersion: v1
kind: Pod
metadata: {name: $1, labels: {app: $1}}
spec:
  restartPolicy: Never
  terminationGracePeriodSeconds: 0
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    seccompProfile: {type: RuntimeDefault}
    $uid_line
  containers:
    - name: probe
      image: $redis_image
      command: [sleep, "3600"]
      env: [${3:-}]
      resources: {requests: {cpu: 10m, memory: 32Mi}, limits: {memory: 64Mi}}
      securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
Y
  k -n "$2" wait --for=condition=Ready "pod/$1" --timeout=90s >/dev/null
}
# Commands sent the way an application sends them: from its namespace, through the proxy
client() { k -n "$APP_NS" exec e2e-client -- timeout 10 "$@" 2>&1; }
app()    { client redis-cli --user app -h "redis.$REDIS_NS.svc" "$@"; }

section "2. Proxy and replication"
check "client pod starts in $APP_NS" probe e2e-client "$APP_NS" "{name: REDISCLI_AUTH, valueFrom: {secretKeyRef: {name: redis-app-auth, key: password}}}"
check "write through the proxy" test "$(app set e2e:key "$RUN" ex 3600)" == OK
for i in 0 1 2; do
  has_key() { [[ "$(rcli redis-$i get e2e:key)" == "$RUN" ]]; }
  check "value replicated to redis-$i" retry 5 has_key
done
replica=$(for i in 0 1 2; do echo redis-$i; done | grep -v "$(masters)" | head -1)
check "a replica refuses writes" grep -q READONLY <<<"$(rcli "$replica" set e2e:x 1)"

section "3. Security"
check "no password: refused" grep -q NOAUTH <<<"$(client env -u REDISCLI_AUTH redis-cli -h "redis.$REDIS_NS.svc" get e2e:key)"
check "app user: normal command allowed" test "$(app get e2e:key)" == "$RUN"
check "app user: FLUSHALL denied" grep -q NOPERM <<<"$(app flushall)"
if probe e2e-stranger "$REDIS_NS"; then
  # DNS must work, otherwise "cannot connect" would prove nothing
  timeout 30 "$KUBE" --context "$KUBE_CONTEXT" -n "$REDIS_NS" exec e2e-stranger -- bash -c \
    "getent hosts redis.$REDIS_NS.svc >/dev/null || exit 9; timeout 4 bash -c '</dev/tcp/redis.$REDIS_NS.svc/6379' 2>/dev/null || exit 7" 2>/dev/null
  check "network policy blocks pods that are not clients" test $? == 7
else fail "network policy probe pod did not start"; fi

section "4. JUnit integration tests, run inside $APP_NS"
k -n "$APP_NS" delete job e2e-junit --ignore-not-found >/dev/null
k -n "$APP_NS" apply -f - >/dev/null <<Y
apiVersion: batch/v1
kind: Job
metadata: {name: e2e-junit}
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 300
  template:
    metadata: {labels: {app: e2e-junit}}
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        seccompProfile: {type: RuntimeDefault}
        $uid_line
      containers:
        - name: junit
          image: $TESTS_IMAGE
          envFrom: [{configMapRef: {name: redis-client}}]
          env:
            - name: SPRING_DATA_REDIS_PASSWORD
              valueFrom: {secretKeyRef: {name: redis-app-auth, key: password}}
          resources: {requests: {cpu: 200m, memory: 512Mi}, limits: {memory: 768Mi}}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
Y
job_done() { [[ "$(k -n "$APP_NS" get job e2e-junit -o jsonpath='{.status.succeeded}{.status.failed}')" == 1 ]]; }
retry 300 job_done
k -n "$APP_NS" logs job/e2e-junit > "$REPORT_DIR/junit-$RUN.log" 2>&1
grep -E '\[(OK|X|S)\]|tests (found|successful|failed|skipped)' "$REPORT_DIR/junit-$RUN.log" | sed 's/^/  /'
check "JUnit job succeeded" test "$(k -n "$APP_NS" get job e2e-junit -o jsonpath='{.status.succeeded}')" == 1
check "no JUnit test was skipped" grep -qE '\[ +0 tests skipped' "$REPORT_DIR/junit-$RUN.log"

section "5. Demo app API"
forward & FWD=$!
api_up() { curl -sf -m 5 "$API/redis" >/dev/null; }
check "API reachable" retry 30 api_up
check "API reports a master with 2 replicas" test "$(curl -s "$API/redis" | jq -r '"\(.role) \(.connectedReplicas)"')" == "master 2"
id=$(publish "hello $RUN" | jq -r .id)
was_consumed() { consumed | jq -e --arg id "$id" 'any(.[]; .message.id==$id)' >/dev/null; }
check "published message is consumed and displayed" retry 15 was_consumed
curl -sN -m 6 "$API/messages/live" > "$TMP/live" & L=$!
sleep 2; live_id=$(publish "live $RUN" | jq -r .id); wait $L
check "published message arrives on the live feed" grep -q "${live_id:-none}" "$TMP/live"

section "6. Failover: master pod deleted"
failover delete delete_master
section "7. Failover: master process hangs"
failover hang freeze_master

section "8. Proxy pod lost"
k -n "$REDIS_NS" delete pod "$(k -n "$REDIS_NS" get pods -l app=redis-proxy -o jsonpath='{.items[0].metadata.name}')" --wait=false >/dev/null
api_write() { publish proxy | jq -e .id >/dev/null 2>&1; }
check "writes continue through the other proxy" retry 15 api_write
check "proxy is replaced" retry 90 all_ready

section "9. Data and backup"
check "value written before the failovers survived" test "$(rcli "$(masters)" get e2e:key)" == "$RUN"
k -n "$REDIS_NS" delete job e2e-backup --ignore-not-found >/dev/null
k -n "$REDIS_NS" create job e2e-backup --from=cronjob/redis-backup >/dev/null
check "backup job completes" k -n "$REDIS_NS" wait --for=condition=Complete job/e2e-backup --timeout=120s

section "Result"
echo "  passed: $PASSED   failed: $FAILED"
echo "  reports: $REPORT_DIR/e2e-$RUN.log, junit-$RUN.log"
sleep 0.5
((FAILED == 0))
