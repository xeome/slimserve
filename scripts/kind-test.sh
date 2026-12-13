#!/usr/bin/env bash
# Needs docker, kind, kubectl and helm on PATH. Without ct on PATH, ct runs from its
# image, which bundles yamllint, yamale and ct's lint config. Run from the repository root as
# `mise exec kind@0.33.0 -- bash scripts/kind-test.sh`, which also puts the
# static helm from .tool-versions on PATH.
# SKIP_BUILD=1 uses the slimserve:ci image already loaded, as CI does; otherwise it builds one.
set -euo pipefail

# The PID suffix lets runs from two worktrees share a host.
cluster=slimserve-ci-$$
ns=slimserve-ci
image=slimserve:ci
nodist=slimserve-ci-nodist-$$
node_image=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
ct_image=quay.io/helmpack/chart-testing:v3.15.0@sha256:54317f2d93730ea9ca1236e3d79cd95d74110b8d733b6ab124e5829209b5f4e4

tmp=$(mktemp -d)
export KUBECONFIG="$tmp/kubeconfig"
install -m 600 /dev/null "$KUBECONFIG"
step=setup
made_cluster=
made_nodist=
pf=

on_exit() {
  local status=$?
  if [ "$status" != 0 ]; then
    echo "FAIL at step: $step"
    if [ -s "$KUBECONFIG" ]; then
      echo "== events in $ns"
      kubectl get events -n "$ns" --sort-by=.lastTimestamp || true
      kubectl get events -n s3 --sort-by=.lastTimestamp || true
      for pod in $(kubectl get pods -n "$ns" -o name 2>/dev/null); do
        echo "== logs of $pod"
        kubectl logs -n "$ns" "$pod" --all-containers --tail=30 || true
        echo "== previous logs of $pod"
        kubectl logs -n "$ns" "$pod" --all-containers --tail=30 --previous || true
      done
      echo "== logs of the stand-in S3"
      kubectl logs -n s3 deploy/s3 --tail=30 || true
    fi
  fi
  [ -z "$pf" ] || kill "$pf" 2>/dev/null || true
  [ -z "$made_nodist" ] || docker rm -f "$nodist" >/dev/null 2>&1 || true
  [ -z "$made_cluster" ] || kind delete cluster --name "$cluster" --kubeconfig "$KUBECONFIG" >/dev/null 2>&1 || true
  rm -rf "$tmp"
  exit "$status"
}
trap on_exit EXIT

begin() {
  step=$1
  echo "== $step"
}

ct() {
  if type -P ct >/dev/null; then
    command ct "$@"
  else
    # The image's helm is 3.16.4, so ct runs on the host's helm, which must be a static binary for the Alpine image.
    # shortcut: ct runs on the image's kubectl 1.32; mount the host's if a node version stops accepting it.
    docker run --rm --network host --user "$(id -u):$(id -g)" -e HOME=/tmp -e KUBECONFIG=/kubeconfig \
      -v "$KUBECONFIG:/kubeconfig:ro" -v "$(type -P helm):/usr/local/bin/helm:ro" -v "$PWD:/work:ro" -w /work "$ct_image" ct "$@"
  fi
}

rpc_all() {
  local expected=$1 code=$2 pod out
  shift 2
  local pending=("$@")
  for _ in $(seq 1 12); do
    local left=()
    for pod in "${pending[@]}"; do
      out=$(kubectl exec -n "$ns" "$pod" -- /app/bin/slimserve rpc "$code" 2>&1 | tail -n 1 || true)
      [ "$out" = "$expected" ] || left+=("$pod")
    done
    pending=("${left[@]}")
    [ "${#pending[@]}" = 0 ] && return 0
    sleep 5
  done
  for pod in "${pending[@]}"; do
    echo "$pod printed $(kubectl exec -n "$ns" "$pod" -- /app/bin/slimserve rpc "$code" 2>&1 | tail -n 1), not $expected"
  done
  return 1
}

begin image
if [ "${SKIP_BUILD:-}" = 1 ]; then
  echo "SKIP_BUILD=1: using the existing $image"
else
  docker build -q -t "$image" . >/dev/null
fi

begin "A container started with no distribution setting takes no cluster connection"
docker run -d --name "$nodist" --ulimit nofile=1048576 --memory 512m -p 127.0.0.1::8080 "$image" >/dev/null
made_nodist=1
port=$(docker port "$nodist" 8080/tcp | head -n 1 | sed 's/.*://')
code=000
for _ in $(seq 1 100); do
  code=$(curl -s -m 2 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$port/.app/healthz" || true)
  [ "$code" = 200 ] && break
  sleep 0.3
done
[ "$code" = 200 ] || { echo "/.app/healthz answered $code"; docker logs "$nodist" 2>&1 | tail -n 20; exit 1; }
# /proc/net/tcp*: field 2 is the local address with the port in hex, field 4 the state, 0A for LISTEN. 8080 is 1F90.
rows=$(docker exec "$nodist" cat /proc/net/tcp /proc/net/tcp6 | awk '$4 == "0A" && $2 !~ /:1F90$/')
[ -z "$rows" ] || { echo "LISTEN rows on a port other than 8080:"; echo "$rows"; exit 1; }

begin "A container with an open-file limit of 1048576 boots under 512 MiB with a port limit of 65536"
# Without +Q in vm.args the VM sizes its port table from the open-file limit, which Docker can set near 1e9.
limit=$(docker exec "$nodist" /app/bin/slimserve eval 'IO.puts(:erlang.system_info(:port_limit))' | tail -n 1)
[ "$limit" = 65536 ] || { echo "port_limit is $limit, want 65536"; exit 1; }
docker rm -f "$nodist" >/dev/null
made_nodist=

begin "ct lint"
ct lint --config ct.yaml --charts manifests/helm

begin cluster
kind create cluster --name "$cluster" --image "$node_image" --kubeconfig "$KUBECONFIG" --wait 2m
made_cluster=1
kind load docker-image "$image" --name "$cluster"

begin "stand-in S3"
kubectl apply -f scripts/kind/s3.yaml
kubectl rollout status -n s3 deployment/s3 --timeout 2m

begin namespace
kubectl create namespace "$ns"
# enforce rejects only Pods, so a breaking Deployment shows as FailedCreate; warn flags the apply itself.
kubectl label namespace "$ns" pod-security.kubernetes.io/enforce=restricted \
  pod-security.kubernetes.io/enforce-version=latest pod-security.kubernetes.io/warn=restricted

begin "ct install"
ct install --config ct.yaml --charts manifests/helm --namespace "$ns" --skip-clean-up \
  --helm-extra-set-args "--set image.main.repository=slimserve --set image.main.tag=ci --set image.main.pullPolicy=Never"

begin probes
# A wrong path still gets Ready through the HTTPS redirect, but the kubelet logs it. Startup failures are normal.
events='{range .items[*]}{.involvedObject.name}: {.message}{"\n"}{end}'
warned=$(kubectl get events -n "$ns" --field-selector reason=ProbeWarning -o jsonpath="$events")
failed=$(kubectl get events -n "$ns" --field-selector reason=Unhealthy -o jsonpath="$events" | grep -E ': (Readiness|Liveness) probe' || true)
[ -z "$warned$failed" ] || { echo "probe events:"; echo "$warned"; echo "$failed"; exit 1; }

begin pods
releases=$(helm list -n "$ns" -q)
[ "$(wc -w <<<"$releases")" = 2 ] || { echo "releases: $releases"; exit 1; }
all=()
s3_pod=
local_pods=()
for release in $releases; do
  read -ra pods <<<"$(kubectl get pods -n "$ns" -l "app=$release-main" -o jsonpath='{.items[*].metadata.name}')"
  [ "${#pods[@]}" = 2 ] || { echo "$release has ${#pods[@]} pods, not 2"; exit 1; }
  all+=("${pods[@]}")
  if helm get values "$release" -n "$ns" -o json | grep -q '"backend":"s3"'; then s3_pod=${pods[0]}; else local_pods+=("${pods[@]}"); fi
done
[ -n "$s3_pod" ] || { echo "no release has storage.backend s3"; exit 1; }
[ "${#local_pods[@]}" = 2 ] || { echo "no release has local storage"; exit 1; }

begin "Erlang cluster"
rpc_all 1 'IO.puts(length(Node.list()))' "${all[@]}"

begin "S3 reachable"
rpc_all true 'IO.puts(match?({:ok, _}, SlimServe.Storage.list([])))' "$s3_pod"

begin "A Helm S3 deploy caches downloads: a second GET answers x-cache: hit"
# The CI values set no write password, so the app's own upload is off.
# 127.0.0.1, because the HTTPS redirect skips only that host.
# || keeps set -e from stopping the script before the object is deleted.
rc=0
out=$(kubectl exec -n "$ns" "$s3_pod" -- /app/bin/slimserve rpc '
  alias SlimServe.Storage.S3.Client
  {:ok, %{status: 200}} = Client.request(:put, "cache-check.txt", body: "cached")
  url = "http://127.0.0.1:#{System.get_env("PORT")}/cache-check.txt"
  get = fn -> Req.get!(url, retry: false, redirect: false) end
  %{status: 200, body: "cached"} = get.()
  %{status: 200, body: "cached"} = second = get.()
  IO.puts(Req.Response.get_header(second, "x-cache"))' 2>&1) || rc=$?
kubectl exec -n "$ns" "$s3_pod" -- /app/bin/slimserve rpc '
  {:ok, _} = SlimServe.Storage.S3.Client.request(:delete, "cache-check.txt")' >/dev/null
[ "$rc" = 0 ] && [ "$(tail -n 1 <<<"$out")" = hit ] || { echo "the check exited $rc:"; echo "$out"; exit 1; }

begin "In the release, a non-ASCII name lists and downloads, and a non-UTF-8 name is left out with no log line"
pod=${local_pods[0]}
# The code stays ASCII: 0xFF is a byte no UTF-8 name holds.
kubectl exec -n "$ns" "$pod" -- /app/bin/slimserve rpc '
  File.mkdir!("/data/non-utf8")
  File.write!("/data/non-utf8/\u00e9.txt", "accent")
  File.write!(<<"/data/non-utf8/bad-", 0xFF, ".txt">>, "bad")'
listed=$(kubectl exec -n "$ns" "$pod" -- /app/bin/slimserve rpc \
  'IO.puts(match?({:ok, [%{name: "\u00e9.txt"}]}, SlimServe.Storage.list(["non-utf8"])))' | tail -n 1)
[ "$listed" = true ] || { echo "the listing is not exactly é.txt"; exit 1; }
kubectl port-forward -n "$ns" "pod/$pod" :8080 >"$tmp/port-forward" 2>&1 &
pf=$!
lport=
for _ in $(seq 1 50); do
  lport=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*/\1/p' "$tmp/port-forward")
  [ -n "$lport" ] && break
  sleep 0.2
done
[ -n "$lport" ] || { cat "$tmp/port-forward"; exit 1; }
body=$(curl -fsS -m 10 "http://127.0.0.1:$lport/non-utf8/%C3%A9.txt")
[ "$body" = accent ] || { echo "é.txt downloaded as: $body"; exit 1; }
# Before the marker request, so a log line from rendering the listing is caught too.
page=$(curl -fsS -m 10 "http://127.0.0.1:$lport/non-utf8/")
[[ $page == *'href="/non-utf8/%C3%A9.txt"'* ]] || { echo "the listing page does not link é.txt"; exit 1; }
[[ $page != *bad-* ]] || { echo "the listing page shows the non-UTF-8 name"; exit 1; }
# The logger is asynchronous: once this request's line shows, a warning from the list above has too.
curl -s -m 10 -o /dev/null "http://127.0.0.1:$lport/non-utf8/end-of-check" || true
# Whole logs into a variable, since grep -q on a pipe can kill kubectl and fail the pipeline.
for _ in $(seq 1 50); do
  logs=$(kubectl logs -n "$ns" "$pod")
  [[ $logs == *'GET /non-utf8/end-of-check'* ]] && break
  sleep 0.2
done
[[ $logs == *'GET /non-utf8/end-of-check'* ]] || { echo "the marker request never logged"; exit 1; }
# Only $pod lists the folder; the other pod shares /data, but its watcher logs no names.
! grep 'Non-unicode filename' <<<"$logs" || { echo "$pod logged the non-UTF-8 name"; exit 1; }
kubectl exec -n "$ns" "$pod" -- /app/bin/slimserve rpc '
  File.rm!(<<"/data/non-utf8/bad-", 0xFF, ".txt">>)
  File.rm_rf!("/data/non-utf8")' >/dev/null

step=done
echo "PASS: both shapes installed, probed, clustered, S3 answered and cached, and non-UTF-8 names stayed quiet"
