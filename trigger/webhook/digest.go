// Package webhook completes webhook events before they reach the providers.
package webhook

import (
	"fmt"
	"time"

	"github.com/keel-hq/keel/extension/credentialshelper"
	"github.com/keel-hq/keel/provider"
	"github.com/keel-hq/keel/registry"
	"github.com/keel-hq/keel/types"
	"github.com/keel-hq/keel/util/image"

	log "github.com/sirupsen/logrus"
)

// lookupTimeout keeps the answer to the webhook within the sender's own timeout
// (10 seconds for GitHub).
const lookupTimeout = 5 * time.Second

// DigestProviders looks up the digest of a webhook's image in the registry, with
// the pull secret of a workload that uses it. Providers need the digest to tell a
// new image from one they already deployed, and not every webhook carries it.
type DigestProviders struct {
	provider.Providers
	registryClient registry.Client
	timeout        time.Duration
}

// New wraps providers for use by the webhook server.
func New(providers provider.Providers, registryClient registry.Client) *DigestProviders {
	return &DigestProviders{Providers: providers, registryClient: registryClient, timeout: lookupTimeout}
}

// Submit adds the digest to the event and passes it on. The event is never held
// back: without a certain digest it is submitted without one and rolls out.
func (p *DigestProviders) Submit(event types.Event) error {
	type result struct {
		digest string
		err    error
	}
	done := make(chan result, 1)
	repo := event.Repository
	go func() {
		digest, err := p.lookup(&repo)
		done <- result{digest, err}
	}()

	var found result
	timer := time.NewTimer(p.timeout)
	defer timer.Stop()
	select {
	case found = <-done:
	case <-timer.C:
		found.err = fmt.Errorf("no answer within %s", p.timeout)
	}

	fields := log.Fields{"image": repo.String(), "webhook_digest": repo.Digest, "registry_digest": found.digest}
	switch {
	case found.err != nil:
		// keep what the webhook said, if anything
		fields["error"] = found.err
		log.WithFields(fields).Warn("trigger.webhook: failed to look up the image digest")
	case found.digest == "":
		// no workload uses this image
	case repo.Digest == "":
		event.Repository.Digest = found.digest
	case repo.Digest != found.digest:
		// A late or repeated webhook, or a registry that is behind. Nodes may
		// pull either image, so do not record one of them as deployed.
		log.WithFields(fields).Warn("trigger.webhook: webhook and registry disagree about the image digest, updating without one")
		event.Repository.Digest = ""
	}
	return p.Providers.Submit(event)
}

// lookup returns an empty digest when no workload uses the image.
func (p *DigestProviders) lookup(repo *types.Repository) (string, error) {
	ref, err := image.Parse(repo.String())
	if err != nil {
		return "", err
	}
	tracked, err := p.Providers.TrackedImages()
	if err != nil {
		return "", err
	}
	tried := make(map[registry.Opts]bool)
	var lastErr error
	for _, ti := range tracked {
		if ti.Image.Repository() != ref.Repository() {
			continue
		}
		opts := registry.Opts{
			Registry: ti.Image.Scheme() + "://" + ti.Image.Registry(),
			Name:     ti.Image.ShortName(),
			Tag:      ref.Tag(),
		}
		if creds, err := credentialshelper.GetCredentials(ti); err == nil {
			opts.Username, opts.Password = creds.Username, creds.Password
		}
		if tried[opts] {
			continue
		}
		tried[opts] = true
		digest, err := p.registryClient.Digest(opts)
		if err == nil && digest != "" {
			return digest, nil
		}
		lastErr = err
	}
	return "", lastErr
}
