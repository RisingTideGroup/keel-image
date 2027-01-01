package kubernetes

import (
	"errors"
	"testing"
	"time"

	"github.com/keel-hq/keel/internal/k8s"
	"github.com/keel-hq/keel/types"

	apps_v1 "k8s.io/api/apps/v1"
	v1 "k8s.io/api/core/v1"
)

const helloWorld = "gcr.io/v2-namespace/hello-world"

type failingImplementer struct {
	*fakeImplementer
	err error
}

func (i *failingImplementer) Update(obj *k8s.GenericResource) error {
	if i.err != nil {
		return i.err
	}
	return i.fakeImplementer.Update(obj)
}

func digestTestProvider(t *testing.T, implementer Implementer, dep *apps_v1.Deployment) *Provider {
	t.Helper()
	cache := &k8s.GenericResourceCache{}
	cache.Add(MustParseGRS([]*apps_v1.Deployment{dep})...)
	approver, teardown := approver()
	t.Cleanup(teardown)
	p, err := NewProvider(implementer, &fakeSender{}, approver, cache)
	if err != nil {
		t.Fatal(err)
	}
	return p
}

func rollouts(t *testing.T, p *Provider, digest string) int {
	t.Helper()
	updated, err := p.processEvent(&types.Event{TriggerName: "native", Repository: types.Repository{
		Name: helloWorld, Tag: "latest", Digest: digest,
	}})
	if err != nil {
		t.Fatal(err)
	}
	return len(updated)
}

// The cache is never refreshed here, as when webhooks arrive back to back.
func TestEventsFasterThanTheCache(t *testing.T) {
	p := digestTestProvider(t, &fakeImplementer{}, latestToLatestDeployment(map[string]string{
		types.KeelDigestsAnnotation: `{"` + helloWorld + `:latest":"` + oldImageDigest + `"}`,
	}))
	for i, step := range []struct {
		digest string
		want   int
	}{
		{newImageDigest, 1},
		{newImageDigest, 0},
		{oldImageDigest, 1}, // tag moved back: the cached annotation is out of date
		{oldImageDigest, 0},
		{"", 1}, // unknown digest always rolls out
		{oldImageDigest, 1},
	} {
		if got := rollouts(t, p, step.digest); got != step.want {
			t.Fatalf("step %d: %d rollouts, want %d", i, got, step.want)
		}
	}
}

func TestRecentDeployExpires(t *testing.T) {
	var r recentDeploys
	r.add("a", "img", newImageDigest)
	if r.get("a")["img"] != newImageDigest || len(r.get("b")) != 0 {
		t.Fatal("recent deploy not found under its own workload only")
	}
	r.entries["a"]["img"] = recentDeploy{digest: newImageDigest, at: time.Now().Add(-2 * recentDeployTTL)}
	if len(r.get("a")) != 0 {
		t.Fatal("expired deploy still used")
	}
	r.add("b", "img", newImageDigest)
	if _, ok := r.entries["a"]; ok {
		t.Fatal("expired deploy not removed")
	}
}

func TestFailedUpdateIsRetriedByTheNextEvent(t *testing.T) {
	impl := &failingImplementer{&fakeImplementer{}, errors.New("conflict")}
	p := digestTestProvider(t, impl, latestToLatestDeployment(map[string]string{}))
	if rollouts(t, p, newImageDigest) != 0 {
		t.Fatal("failed update reported as done")
	}
	impl.err = nil
	if rollouts(t, p, newImageDigest) != 1 {
		t.Fatal("update skipped after a failed one")
	}
}

// Nothing is recorded for a workload that Keel has not updated yet.
func TestWorkloadDeployedBySomeoneElse(t *testing.T) {
	settled := apps_v1.DeploymentStatus{ObservedGeneration: 2, Replicas: 1, UpdatedReplicas: 1, ReadyReplicas: 1}
	for _, tc := range []struct {
		name   string
		change func(*apps_v1.Deployment, *v1.PodList)
		want   int
	}{
		{"already runs the image", func(*apps_v1.Deployment, *v1.PodList) {}, 0},
		{"rollout not seen by the controller", func(d *apps_v1.Deployment, _ *v1.PodList) { d.Generation = 3 }, 1},
		{"rollout in progress", func(d *apps_v1.Deployment, _ *v1.PodList) { d.Status.Replicas = 2 }, 1},
		{"pod not ready", func(d *apps_v1.Deployment, _ *v1.PodList) { d.Status.ReadyReplicas = 0 }, 1},
		{"runs another image", func(_ *apps_v1.Deployment, p *v1.PodList) {
			p.Items[0].Status.ContainerStatuses[0].ImageID = helloWorld + "@" + oldImageDigest
		}, 1},
		{"pods disagree", func(_ *apps_v1.Deployment, p *v1.PodList) {
			p.Items = append(p.Items, latestToLatestPods(helloWorld+"@"+oldImageDigest).Items...)
		}, 1},
		{"digest not reported", func(_ *apps_v1.Deployment, p *v1.PodList) {
			p.Items[0].Status.ContainerStatuses[0].ImageID = ""
		}, 1},
		{"no pods", func(_ *apps_v1.Deployment, p *v1.PodList) { p.Items = nil }, 1},
		{"scaled to zero", func(d *apps_v1.Deployment, _ *v1.PodList) {
			zero := int32(0)
			d.Spec.Replicas = &zero
			d.Status = apps_v1.DeploymentStatus{ObservedGeneration: 2}
		}, 1},
		{"Keel recorded another digest", func(d *apps_v1.Deployment, _ *v1.PodList) {
			d.Annotations[types.KeelDigestsAnnotation] = `{"` + helloWorld + `:latest":"` + oldImageDigest + `"}`
		}, 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dep := latestToLatestDeployment(map[string]string{})
			dep.Generation = 2
			dep.Status = settled
			pods := latestToLatestPods(helloWorld + "@" + newImageDigest)
			tc.change(dep, pods)
			p := digestTestProvider(t, &fakeImplementer{podList: pods}, dep)
			if got := rollouts(t, p, newImageDigest); got != tc.want {
				t.Fatalf("%d rollouts, want %d", got, tc.want)
			}
		})
	}
}
