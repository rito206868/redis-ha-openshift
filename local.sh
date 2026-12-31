#!/bin/bash
# Local test environment on Podman, for Linux and macOS. On Windows use local.ps1.
#   ./local.sh up        create the cluster, build the images, deploy Redis and the demo app
#   ./local.sh test      run the end-to-end test, including failover (a few minutes)
#   ./local.sh deploy    rebuild the images and deploy again to the running cluster
#   ./local.sh status    show what is running
#   ./local.sh undeploy  remove Redis and the app (with all data), keep the cluster
#   ./local.sh down      delete the whole cluster
# Uses its own kubeconfig (.local/kubeconfig). Your own kubeconfig is never read or changed.
set -euo pipefail
cd "$(dirname "$0")"
ROOT=$PWD
KIND_VERSION=v0.33.0
NODE_IMAGE=docker.io/kindest/node:v1.34.11@sha256:44e222ee2132dab25ff87301682f89eb82c7880ea3a1bf543bfe9708fd08d67d
CLUSTER=redis-lab
TOOLBOX=localhost/redis-toolbox:1.0.0
APP=localhost/redis-demo-app:1.0.0
TESTS=localhost/redis-demo-tests:1.0.0
KIND=$ROOT/.local/bin/kind
export KUBECONFIG=$ROOT/.local/kubeconfig KIND_EXPERIMENTAL_PROVIDER=podman

step() { printf '\n>> %s\n' "$*"; }
die()  { echo "$*" >&2; exit 1; }
get_kind() {
  [[ -x $KIND ]] && return
  local platform sha
  platform=$(uname -s | tr '[:upper:]' '[:lower:]')-$(uname -m | sed 's/x86_64/amd64/; s/aarch64/arm64/')
  case $platform in
    linux-amd64) sha=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d ;;
    linux-arm64) sha=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 ;;
    darwin-amd64) sha=5a99f26f57246dc9319dd294803313197a0f34d33c525b3ea8b655db5916ece0 ;;
    darwin-arm64) sha=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f ;;
    *) die "No kind binary for $platform" ;;
  esac
  step "Downloading kind $KIND_VERSION"
  mkdir -p "$(dirname "$KIND")"
  curl -fsSL -o "$KIND.download" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_VERSION/kind-$platform"
  if command -v sha256sum >/dev/null; then echo "$sha  $KIND.download" | sha256sum -c - >/dev/null
  else echo "$sha  $KIND.download" | shasum -a 256 -c - >/dev/null; fi || die "kind: checksum mismatch"
  chmod +x "$KIND.download"; mv "$KIND.download" "$KIND"
}
has_cluster()  { "$KIND" get clusters 2>/dev/null | grep -qx "$CLUSTER"; }
need_cluster() { has_cluster || die "No cluster. Run: ./local.sh up"; start_nodes; }
start_nodes() {   # the nodes stay stopped after a reboot
  local nodes; nodes=$(podman ps -aq --filter "label=io.x-k8s.kind.cluster=$CLUSTER" --filter status=exited)
  [[ -z $nodes ]] && return
  step "Starting the stopped cluster nodes"
  podman start $nodes >/dev/null
  # "Ready" is remembered from before the stop, so wait for the pods as well
  local i; for i in $(seq 60); do
    sleep 5
    podman exec "$CLUSTER-control-plane" kubectl --kubeconfig /etc/kubernetes/admin.conf wait --for=condition=Ready nodes --all --timeout=5s >/dev/null 2>&1 &&
    podman exec "$CLUSTER-control-plane" kubectl --kubeconfig /etc/kubernetes/admin.conf -n kube-system rollout status daemonset/kindnet --timeout=5s >/dev/null 2>&1 && return
  done
  die "The cluster did not come back. Run: ./local.sh down, then up"
}
build_images() {
  step "Building the images (unit tests run here)"
  podman build -q -t "$TOOLBOX" toolbox
  podman build -q --target app -t "$APP" app
  podman build -q --target tests -t "$TESTS" app
}
load_images() {
  step "Loading the app images into the cluster"
  rm -f .local/images.tar
  podman save -q --multi-image-archive -o .local/images.tar "$APP" "$TESTS"
  "$KIND" load image-archive .local/images.tar --name "$CLUSTER"
  rm -f .local/images.tar
}
toolbox() {   # joins the cluster's own network, so it uses the internal API address
  (umask 077; "$KIND" get kubeconfig --internal --name "$CLUSTER" 2>/dev/null > .local/kubeconfig-internal)
  podman run --rm --network kind --security-opt label=disable -v "$ROOT:/work" -e KUBECONFIG=/work/.local/kubeconfig-internal \
    -e ANSIBLE_CONFIG=/work/ansible/ansible.cfg -e PYTHONWARNINGS=ignore "$TOOLBOX" "$@"
}
playbook() { local name=$1; shift; toolbox ansible-playbook -i ansible/inventories/local.yml "ansible/$name.yml" "$@"; }

command=${1:-}
case $command in up|test|deploy|status|undeploy|down) ;; *) sed -n '2,9s/^# \{0,1\}//p' "$0"; exit 1 ;; esac
podman info >/dev/null 2>&1 || die "Podman does not answer. On macOS run: podman machine start"
mkdir -p .local
get_kind
case $command in
  up)
    build_images
    if has_cluster; then start_nodes; else
      step "Creating the cluster"
      "$KIND" create cluster --config local/kind-config.yaml --image "$NODE_IMAGE" --wait 120s
    fi
    load_images; step Deploying; playbook deploy
    printf '\nReady: http://localhost:18080\n' ;;
  deploy)
    need_cluster; build_images; load_images; step Deploying; playbook deploy
    # The image tag does not change, so restart to pick up a new build
    toolbox kubectl -n redis-demo rollout restart deployment/redis-demo-app
    toolbox kubectl -n redis-demo rollout status deployment/redis-demo-app --timeout=300s ;;
  test) need_cluster; step Testing; playbook test ;;
  status) need_cluster; toolbox kubectl get nodes; toolbox kubectl get pods,svc,pvc -A -l '!tier,!k8s-app' -o wide ;;
  undeploy) need_cluster; step "Removing Redis and the app"; playbook destroy -e confirm_destroy=yes ;;
  down) step "Deleting the cluster"; "$KIND" delete cluster --name "$CLUSTER"; rm -f .local/kubeconfig* ;;
esac
