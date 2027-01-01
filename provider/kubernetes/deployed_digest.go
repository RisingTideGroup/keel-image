package kubernetes

import (
	"encoding/json"
	"sync"
	"time"

	"github.com/keel-hq/keel/internal/k8s"
	"github.com/keel-hq/keel/types"
	"github.com/keel-hq/keel/util/image"

	log "github.com/sirupsen/logrus"
	apps_v1 "k8s.io/api/apps/v1"
)

// recentDeployTTL only has to outlast the delay between updating a workload
// and seeing that update in the informer cache.
const recentDeployTTL = time.Minute

type recentDeploy struct {
	digest string // empty when the rollout had no known digest
	at     time.Time
}

// recentDeploys remembers the rollouts of the last minute. Two webhooks for one
// push can arrive faster than the cache sees the first rollout, and the cached
// annotations would then let the second one restart the workload again.
type recentDeploys struct {
	mu      sync.Mutex
	entries map[string]map[string]recentDeploy // workload identifier, image
}

func (r *recentDeploys) add(identifier, img, digest string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	now := time.Now()
	for id, images := range r.entries {
		for name, entry := range images {
			if now.Sub(entry.at) > recentDeployTTL {
				delete(images, name)
			}
		}
		if len(images) == 0 {
			delete(r.entries, id)
		}
	}
	if r.entries == nil {
		r.entries = make(map[string]map[string]recentDeploy)
	}
	if r.entries[identifier] == nil {
		r.entries[identifier] = make(map[string]recentDeploy)
	}
	r.entries[identifier][img] = recentDeploy{digest: digest, at: now}
}

func (r *recentDeploys) get(identifier string) map[string]string {
	r.mu.Lock()
	defer r.mu.Unlock()
	digests := make(map[string]string)
	for img, entry := range r.entries[identifier] {
		if time.Since(entry.at) <= recentDeployTTL {
			digests[img] = entry.digest
		}
	}
	return digests
}

// refreshDeployedDigests brings the keel.sh/digests annotation of a cached
// workload up to date before it is compared with an event. An image whose digest
// is not certain is left out, so that the event rolls it out.
func (p *Provider) refreshDeployedDigests(resource *k8s.GenericResource, repo *types.Repository) {
	if repo.Digest == "" {
		return
	}
	ref, err := image.Parse(repo.String())
	if err != nil {
		return
	}
	digests := deployedDigests(resource)
	recent := p.recentDeploys.get(resource.Identifier)
	for img, digest := range recent {
		if digest == "" {
			delete(digests, img)
		} else {
			digests[img] = digest
		}
	}
	_, isRecent := recent[ref.Remote()]
	if digests[ref.Remote()] == "" && !isRecent && p.settledOn(resource, ref, repo.Digest) {
		// first deployed by someone else, such as a CI job
		digests[ref.Remote()] = repo.Digest
	}
	if digests[ref.Remote()] == repo.Digest {
		log.WithFields(log.Fields{
			"name":      resource.Name,
			"namespace": resource.Namespace,
			"kind":      resource.Kind(),
			"image":     ref.Remote(),
			"digest":    repo.Digest,
		}).Info("provider.kubernetes: workload already has this image digest, no update needed")
	}
	setDeployedDigests(resource, digests)
}

// settledOn reports whether a Deployment has no rollout in progress and all its
// pods run digest. Anything less certain is false.
func (p *Provider) settledOn(resource *k8s.GenericResource, ref *image.Reference, digest string) bool {
	dep, ok := resource.GetResource().(*apps_v1.Deployment)
	if !ok || dep.Status.ObservedGeneration < dep.Generation {
		return false
	}
	want := int32(1)
	if dep.Spec.Replicas != nil {
		want = *dep.Spec.Replicas
	}
	s := dep.Status
	if want == 0 || s.Replicas != want || s.UpdatedReplicas != want || s.ReadyReplicas != want {
		return false
	}
	found := false
	for img, running := range p.runningDigests.Resolve(resource) {
		if r, err := image.Parse(img); err != nil || r.Remote() != ref.Remote() {
			continue
		}
		if len(running) != 1 || running[0] != digest {
			return false
		}
		found = true
	}
	return found
}

func setDeployedDigests(resource *k8s.GenericResource, digests map[string]string) {
	annotations := resource.GetAnnotations()
	if len(digests) == 0 {
		delete(annotations, types.KeelDigestsAnnotation)
	} else {
		encoded, _ := json.Marshal(digests)
		annotations[types.KeelDigestsAnnotation] = string(encoded)
	}
	resource.SetAnnotations(annotations)
}
