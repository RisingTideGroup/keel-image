#!/usr/bin/env bash
# Unit tests. Some upstream tests read live public registries. They run separately and
# only warn, because an outage there says nothing about this code (and one panics, which
# would hide the results of every other test in its package).
set -euo pipefail
cd "$(dirname "$0")/.."
LIVE='^(TestGetNonDockerRegistryTags|TestGetNonDockerRegistryManifest|TestGetQuayRegistryManifest|TestGetDockerHubManyTags|TestGetDigest|TestGetDigestDockerHub)$'
go vet ./cmd/... ./registry/... ./trigger/... ./pkg/... 
packages=$(go list ./... | grep -v '/tests$')
# shellcheck disable=SC2086
go test -skip "$LIVE" $packages
for t in $(echo "$LIVE" | tr -d '^$()' | tr '|' ' '); do
  if out=$(go test -count=1 -run "^$t\$" ./registry/... 2>&1); then echo "live registry test $t: ok"
  else echo "::warning::live registry test $t failed: $(grep -m1 -E 'panic:|_test.go:|FAIL' <<<"$out")"; fi
done
