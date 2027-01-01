# Rising Tide's Keel image

This fork builds [Keel](https://github.com/keel-hq/keel) for our Kubernetes clusters: the
upstream release named in `rtg/version.env`, minus features we don't use, with current
dependencies and base images. Our branch is `rtg/main`; `master` mirrors upstream.

    ghcr.io/risingtidegroup/keel-image:<keel version>-rtg.<n>@sha256:...   (linux/amd64)

Versions are never overwritten and there is no `latest`. Deploy by version **and** digest.

## What differs from upstream

`git log --first-parent <keel version>..rtg/main` lists it. In short:

- **Removed:** Helm provider, Pub/Sub trigger, Slack and HipChat bots, outside notifiers
  (Slack, Discord, Teams, Mattermost, mail, webhook, shoutrrr), AWS ECR and GCR credential
  helpers. Their settings (`HELM3_PROVIDER`, `PUBSUB`, `SLACK_*`, ...) do nothing.
- **Changed:** `/v1/webhooks/registry` asks for credentials when `AUTHENTICATED_WEBHOOKS=true`,
  like the other webhooks.
- **Fixed:** a changed `keel.sh/pollSchedule` no longer stops polling (upstream PR 956).
- **Fixed:** one release restarts a workload once when webhook and poll are both on. Keel records
  the image digest it deployed in `keel.sh/digests` and skips an event for the same digest
  (upstream commit `fb371359`, after 0.22.4). Ours on top: a webhook without a digest gets it
  from the registry, webhooks arriving together count as one, and a Deployment whose ready pods
  all run the digest already is left alone. If the digest is unknown, or webhook and registry
  disagree, the workload is updated. Sending a webhook again is therefore no longer a way to
  restart a workload.
- **Updated:** Go, Alpine, Node, and the Go and npm packages scanners flagged.

`rtg/e2e/keel.yaml` is a complete example of running it locked down; CI deploys that file.

## Release a new image

1. Make the change on a branch, raise `RTG_REVISION` in `rtg/version.env`, open a pull request
   into `rtg/main`.
2. Merge with **Create a merge commit**. The Build workflow tests, scans, runs the end-to-end
   test and publishes. The digest is in the run summary.

Without a version change, Build tests everything and publishes nothing.

## Take an upstream release

    git fetch https://github.com/keel-hq/keel tag <version>
    git checkout -b upstream-<version> rtg/main
    git merge <version>

Never rebase or squash `rtg/main`; that breaks later merges. Expect "deleted by us" conflicts
in the removed features (`git rm` them) and in `.github/workflows` (keep only `rtg-*.yml`).
Then set `KEEL_VERSION`, reset `RTG_REVISION` to 1, run `go mod tidy`, and open a pull request.

## Findings we can't fix yet

List them in `rtg/exceptions.yaml` with a reason and an expiry date at most 90 days ahead.
Build fails on anything else rated MEDIUM or higher, and on expired entries. The Weekly check
workflow rescans the published image and looks for new upstream releases.

## Licenses

Keel is MPL-2.0 (`LICENSE`). `internal/registryauth` is BSD-licensed code from
rusenask/docker-registry-client; its license is in that folder.
