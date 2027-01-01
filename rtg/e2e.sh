#!/usr/bin/env bash
# End-to-end test in a throwaway kind cluster: rtg/e2e.sh IMAGE
#
# Checks that Keel, run as rtg/e2e/keel.yaml runs it, rolls a Deployment when its tag moves:
# once through the authenticated webhook and once through the 5-minute poll, reading a
# private registry with the Deployment's own pull secret. Bad credentials are rejected, and
# a release announced by several webhooks and then found by the poll rolls out once.
#
# TEST_REPO, REG_USER and REG_PASS name a GHCR repository to push test images to; with
# REQUIRE_PRIVATE=1 the run fails if it is public. Without them a local password-protected
# registry is used.
set -euo pipefail
image=$1; here=$(cd "$(dirname "$0")" && pwd); cluster=keel-e2e; work=$(mktemp -d)
: "${NODE_IMAGE:=kindest/node:v1.36.4@sha256:099e049362a1526b2db71494e1947aae99bd16290d7c895f2b7ea312e3cbfaed}"
registry_image=registry:3@sha256:b16f50434f3fc0f545c4b340b166b0d80f229c027859729bff1407396d006586
base_image=alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e
export KUBECONFIG=$work/kubeconfig DOCKER_CONFIG=$work/docker
password=$(openssl rand -hex 16)
say() { echo "--- $*"; }
die() { echo "::error::$*"; exit 1; }
cleanup() {
  code=$?
  if [ "$code" != 0 ]; then
    kubectl -n keel logs deploy/keel --tail=150 || true
    kubectl -n keel describe pods || true
    kubectl -n demo get deploy,pods -o wide || true
    kubectl -n demo get events --sort-by=.lastTimestamp | tail -20 || true
  fi
  [ -n "${E2E_KEEP:-}" ] || { kind delete cluster --name $cluster; docker rm -f keel-e2e-registry; } >/dev/null 2>&1 || true
  rm -rf "$work"; exit "$code"
}
trap cleanup EXIT

say "cluster"
kind create cluster --name $cluster --image "$NODE_IMAGE" --wait 120s
kind load docker-image --name $cluster "$image"

if [ -z "${TEST_REPO:-}" ]; then
  say "local registry with a password"
  REG_USER=puller REG_PASS=$(openssl rand -hex 12) insecure=true
  hash=$(docker run --rm --entrypoint htpasswd httpd:2-alpine@sha256:5f1037c652aeef1cba075073b478cccb3427c3926acf939f838f3eba33425b34 -Bbn "$REG_USER" "$REG_PASS")
  docker run -d --name keel-e2e-registry --network kind -p 127.0.0.1:5001:5000 \
    -e REGISTRY_AUTH=htpasswd -e REGISTRY_AUTH_HTPASSWD_REALM=e2e -e REGISTRY_AUTH_HTPASSWD_PATH=/htpasswd \
    --entrypoint sh "$registry_image" -c "printf '%s\n' '$hash' > /htpasswd && exec registry serve /etc/distribution/config.yml" >/dev/null
  push_repo=localhost:5001/keel-e2e TEST_REPO=keel-e2e-registry:5000/keel-e2e
  for node in $(kind get nodes --name $cluster); do
    docker exec "$node" sh -c 'mkdir -p /etc/containerd/certs.d/keel-e2e-registry:5000 &&
      echo "[host.\"http://keel-e2e-registry:5000\"]" > /etc/containerd/certs.d/keel-e2e-registry:5000/hosts.toml'
  done
  sleep 2
else
  insecure=false push_repo=$TEST_REPO
fi
docker login "${push_repo%%/*}" -u "$REG_USER" --password-stdin <<<"$REG_PASS" >/dev/null 2>&1 || die "cannot log in to ${push_repo%%/*}"

# push VERSION TAG: a small image whose content (and digest) depends on VERSION
push() {
  printf 'FROM %s\nLABEL v=%s\nUSER 65532\nCMD ["sleep","1000000"]\n' "$base_image" "$1-$RANDOM$RANDOM" | docker build -q -t "$push_repo:$2" - >/dev/null
  # GHCR sometimes answers "blob unknown" right after a layer was first uploaded.
  for try in 1 2 3 4; do
    docker push -q "$push_repo:$2" >/dev/null && break
    [ "$try" -lt 4 ] || die "cannot push $push_repo:$2"
    sleep $((try * 5))
  done
  docker inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$push_repo:$2" | grep -F "$push_repo@" | head -1 | cut -d@ -f2
}

say "first images and Deployments"
kubectl create namespace demo >/dev/null
kubectl -n demo create secret docker-registry pull-secret --docker-server="${TEST_REPO%%/*}" \
  --docker-username="$REG_USER" --docker-password="$REG_PASS" >/dev/null
for name in by-poll by-webhook not-allowed; do
  push 1 $name >/dev/null
  sed "s|TEST_REPO|$TEST_REPO|; s|NAME|$name|" "$here/e2e/demo.yaml" | kubectl apply -f - >/dev/null
done
if [ "$insecure" = false ]; then
  repo=${TEST_REPO#*/}
  token=$(curl -s "https://ghcr.io/token?scope=repository:$repo:pull&service=ghcr.io" | jq -r '.token // empty')
  code=$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $token" "https://ghcr.io/v2/$repo/tags/list")
  if [ "$code" != 200 ]; then say "$TEST_REPO is private: an anonymous read gets HTTP $code"
  elif [ -n "${REQUIRE_PRIVATE:-}" ]; then die "$TEST_REPO is public; this run needs a private package"
  else say "$TEST_REPO is public: this run covers signing in to GHCR, not private access"; fi
fi
kubectl -n demo rollout status deploy --timeout=120s

say "Keel"
sed "s|IMAGE_REF|$image|; s|WEBHOOK_PASSWORD|$password|; s|\"INSECURE\"|\"$insecure\"|" "$here/e2e/keel.yaml" | kubectl apply -f - >/dev/null
kubectl -n keel rollout status deploy/keel --timeout=120s
kubectl -n keel port-forward deploy/keel 19300:9300 >/dev/null & sleep 3
[ "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:19300/healthz)" = 200 ] || die "/healthz"

generation() { kubectl -n demo get deploy "$1" -o jsonpath='{.metadata.generation}'; }
running() { kubectl -n demo get pods -l app="$1" --field-selector=status.phase=Running -o jsonpath='{range .items[*]}{.status.containerStatuses[0].imageID}{"\n"}{end}'; }
# rolled NAME DIGEST SECONDS: wait until the only running pod has DIGEST
rolled() {
  for _ in $(seq "$3"); do
    if [ "$(running "$1" | grep -c .)" = 1 ] && running "$1" | grep -qF "$2"; then return 0; fi
    sleep 1
  done
  return 1
}
hook() { # hook PATH BODY [curl options]
  p=$1 b=$2; shift 2
  curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' "$@" -d "$b" "http://127.0.0.1:19300/v1/webhooks/$p"
}

say "waiting for Keel to start watching the images"
for _ in $(seq 120); do
  [ "$(kubectl -n keel logs deploy/keel | grep -c 'new watch tag digest job added')" -ge 3 ] && break; sleep 1
done
[ "$(kubectl -n keel logs deploy/keel | grep -c 'new watch tag digest job added')" -ge 3 ] || die "Keel is not watching all three images"
started=$SECONDS

say "webhook: bad credentials are rejected and change nothing"
digest=$(push 2 by-webhook)
body="{\"name\":\"$TEST_REPO\",\"tag\":\"by-webhook\",\"digest\":\"$digest\"}"
note="{\"events\":[{\"action\":\"push\",\"target\":{\"repository\":\"${TEST_REPO#*/}\",\"tag\":\"by-webhook\",\"digest\":\"$digest\"},\"request\":{\"host\":\"${TEST_REPO%%/*}\"}}]}"
[ "$(hook native "$body")" = 401 ] || die "native webhook accepted a request without credentials"
[ "$(hook native "$body" -u ci:wrong)" = 401 ] || die "native webhook accepted a wrong password"
[ "$(hook registry "$note")" = 401 ] || die "registry webhook accepted a request without credentials"
sleep 5
[ "$(generation by-webhook)" = 1 ] || die "a rejected webhook changed the Deployment"

say "webhook: right password rolls the Deployment"
[ "$(hook native "$body" -u "ci:$password")" = 200 ] || die "native webhook refused the right password"
rolled by-webhook "$digest" 90 || die "by-webhook is not running $digest"
[ "$(generation by-webhook)" = 2 ] || die "by-webhook was updated more than once"

say "webhook without a digest, sent three times at once, rolls the Deployment once"
digest=$(push 3 by-webhook); senders=()
for _ in 1 2 3; do hook native "{\"name\":\"$TEST_REPO\",\"tag\":\"by-webhook\"}" -u "ci:$password" >/dev/null & senders+=($!); done
wait "${senders[@]}"
rolled by-webhook "$digest" 90 || die "by-webhook is not running $digest"
[ "$(generation by-webhook)" = 3 ] || die "by-webhook was updated more than once"
skips() { kubectl -n keel logs deploy/keel | grep 'already has this image digest' | grep -c 'name=by-webhook' || true; }
skipped=$(skips)

say "poll: moving the tag rolls the Deployment within the 5-minute schedule"
digest=$(push 2 by-poll); push 2 not-allowed >/dev/null
rolled by-poll "$digest" 400 || die "by-poll is not running $digest"
echo "rolled $((SECONDS - started))s after watching began"

say "poll after webhook: the release that the webhook rolled out is not rolled out again"
for _ in $(seq 60); do [ "$(skips)" -gt "$skipped" ] && break; sleep 1; done
[ "$(skips)" -gt "$skipped" ] || die "the poll did not look at by-webhook"
[ "$(generation by-webhook)" = 3 ] || die "the poll restarted by-webhook"

say "RBAC: a Deployment Keel may not update stays as it is"
for _ in $(seq 60); do kubectl -n keel logs deploy/keel | grep -q 'not-allowed.*forbidden' && break; sleep 1; done
kubectl -n keel logs deploy/keel | grep -q 'not-allowed.*forbidden' || die "expected a forbidden update of not-allowed"
[ "$(generation not-allowed)" = 1 ] || die "not-allowed was updated"

say "Keel stayed healthy"
[ "$(kubectl -n keel get pods -l app=keel -o jsonpath='{.items[0].status.containerStatuses[0].restartCount}')" = 0 ] || die "Keel restarted"
pid=$(docker exec $cluster-control-plane pgrep -x keel | head -1)
docker exec $cluster-control-plane grep -E '^(VmHWM|Uid|Gid|CapEff)' "/proc/$pid/status"
echo "PASS"
