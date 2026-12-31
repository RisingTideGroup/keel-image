#!/usr/bin/env bash
# Tests keel-private-test.ps1: test.sh POWERSHELL ASSETS KEEL KEEL_YAML
#   POWERSHELL  powershell or pwsh     ASSETS  folder with etcd, kube-apiserver and kubectl
#   KEEL        a keel binary          KEEL_YAML  a manifest with Keel's ClusterRole and Deployment
# Real Keel, with the narrow rights the script gives it, against a real kube-apiserver.
# registry.py stands in for GHCR, controllers.sh for the controllers and the nodes.
# Paths are relative to a work folder, so this also runs in Git Bash on Windows.
set -euo pipefail
shell=$1; here=$(cd "$(dirname "$0")" && pwd)
assets=$(cd "$2" && pwd); export PATH="$assets:$PATH" MSYS_NO_PATHCONV=1 KUBECONFIG=adm.kc
keel=$(cd "$(dirname "$3")" && pwd)/$(basename "$3"); yaml=$(cd "$(dirname "$4")" && pwd)/$(basename "$4")
work=$(mktemp -d); cd "$work"; mkdir reg; cp "$here"/* .; cp "$yaml" keel.yaml
pids=(); trap 'kill "${pids[@]}" 2>/dev/null || true' EXIT
openssl genrsa -out sa.key 2048 2>/dev/null
printf 'admtok,admin,1,system:masters\nkeeltok,system:serviceaccount:keel:keel,2,"system:serviceaccounts,system:serviceaccounts:keel"\n' > tok.csv
etcd --data-dir etcd --listen-client-urls http://127.0.0.1:2379 --advertise-client-urls http://127.0.0.1:2379 --listen-peer-urls http://127.0.0.1:2380 >etcd.log 2>&1 & pids+=($!)
kube-apiserver --etcd-servers=http://127.0.0.1:2379 --cert-dir=certs --secure-port=6443 --bind-address=127.0.0.1 --token-auth-file=tok.csv --authorization-mode=RBAC --service-account-issuer=https://x --service-account-key-file=sa.key --service-account-signing-key-file=sa.key --service-cluster-ip-range=10.0.0.0/24 --disable-admission-plugins=ServiceAccount >api.log 2>&1 & pids+=($!)
python=$(command -v python3 || command -v python)
"$python" registry.py reg >reg.log 2>&1 & pids+=($!)
for u in adm keel; do
  printf 'apiVersion: v1\nkind: Config\nclusters: [{name: c, cluster: {server: "https://127.0.0.1:6443", insecure-skip-tls-verify: true}}]\nusers: [{name: u, user: {token: %stok}}]\ncontexts: [{name: x, context: {cluster: c, user: u}}]\ncurrent-context: x\n' $u > $u.kc
done
for _ in $(seq 60); do kubectl get --raw /readyz >/dev/null 2>&1 && break; sleep 1; done
kubectl create ns keel; kubectl create ns demo # keel.yaml has a Role there
kubectl apply -f keel.yaml >/dev/null
kubectl -n keel patch deploy keel --subresource=status -p '{"status":{"replicas":1,"readyReplicas":1}}'
bash controllers.sh >controllers.log 2>&1 & pids+=($!)
POLL_SCAN_INTERVAL=5s XDG_DATA_HOME=. UI_DIR=none INSECURE_REGISTRY=true BASIC_AUTH_USER=a BASIC_AUTH_PASSWORD=pw AUTHENTICATED_WEBHOOKS=true "$keel" --no-incluster --kubeconfig keel.kc >keel.log 2>&1 & pids+=($!)

logs() { for f in keel.log controllers.log reg.log api.log; do echo "--- $f"; tail -n 15 $f | cut -c1-400; done; }
for _ in $(seq 30); do curl -sf http://127.0.0.1:9300/healthz >/dev/null && break; sleep 1; done
curl -sf http://127.0.0.1:9300/healthz >/dev/null || { echo 'FAILED: Keel does not start'; logs; exit 1; }

run() { "$shell" -NoProfile -ExecutionPolicy RemoteSigned -File test-run.ps1 "$@" 2>&1 | tr -d '\r' | tee run.log; }
expect() { # expect WHAT TEXT ARGUMENTS...
  local what=$1 text=$2; shift 2; echo "=== $what"
  run "$@"
  grep -qF -- "$text" run.log || { echo "FAILED: $what: expected '$text'"; logs; exit 1; }
}
expect 'a public image is refused' 'is public, so it would prove nothing' localhost:5001/acme/pub:main
expect 'an image without a tag is refused' 'is not like' localhost:5001/acme/app
expect 'a missing tag is reported' 'HTTP 404' localhost:5001/acme/app:nope
expect 'a wrong token is reported' 'refused the login (HTTP 403)' localhost:5001/acme/app:main bad
! grep -q PUT-OK reg.log || { echo 'FAILED: a refused run wrote a tag'; exit 1; }
[ -z "$(kubectl get ns keel-test --ignore-not-found -o name)" ] || { echo 'FAILED: a refused run made the namespace'; exit 1; }
expect 'a whole run' 'PASS: Keel rolled out' localhost:5001/acme/app:main
kubectl -n keel-test delete deploy,pod --all --force --grace-period=0 >/dev/null 2>&1 || true
expect 'a leftover namespace is refused' 'is there already' localhost:5001/acme/app:main
# No namespace controller runs here, so finish the deletion for it.
printf '{"apiVersion":"v1","kind":"Namespace","metadata":{"name":"keel-test"},"spec":{"finalizers":[]}}' | kubectl replace --raw /api/v1/namespaces/keel-test/finalize -f - >/dev/null
expect 'a whole run in a UTF-8 console' 'PASS: Keel rolled out' localhost:5001/acme/app:main -Utf8Console
echo 'ALL PASSED'
