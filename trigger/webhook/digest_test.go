package webhook

import (
	"errors"
	"testing"
	"time"

	"github.com/keel-hq/keel/registry"
	"github.com/keel-hq/keel/types"
	"github.com/keel-hq/keel/util/image"
)

const (
	digestA = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	digestB = "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
)

type fakeProviders struct {
	images    []string
	err       error
	submitted []types.Event
}

func (f *fakeProviders) Submit(event types.Event) error {
	f.submitted = append(f.submitted, event)
	return nil
}

func (f *fakeProviders) TrackedImages() ([]*types.TrackedImage, error) {
	var tracked []*types.TrackedImage
	for _, name := range f.images {
		ref, err := image.Parse(name)
		if err != nil {
			return nil, err
		}
		tracked = append(tracked, &types.TrackedImage{Image: ref})
	}
	return tracked, f.err
}
func (f *fakeProviders) List() []string { return nil }
func (f *fakeProviders) Stop()          {}

type fakeRegistry struct {
	registry.Client
	digest string
	err    error
	block  chan struct{}
	calls  []registry.Opts
}

func (f *fakeRegistry) Digest(opts registry.Opts) (string, error) {
	if f.block != nil {
		<-f.block
	}
	f.calls = append(f.calls, opts)
	return f.digest, f.err
}

func TestSubmitDigest(t *testing.T) {
	const name = "ghcr.io/org/app"
	for _, tc := range []struct {
		name      string
		tracked   []string
		webhook   string
		registry  fakeRegistry
		tracksErr error
		want      string
		wantCalls int
	}{
		{"webhook without digest", []string{name + ":latest"}, "", fakeRegistry{digest: digestA}, nil, digestA, 1},
		{"same image in several workloads is looked up once", []string{name + ":latest", name + ":v1"}, "", fakeRegistry{digest: digestA}, nil, digestA, 1},
		{"webhook and registry agree", []string{name + ":latest"}, digestA, fakeRegistry{digest: digestA}, nil, digestA, 1},
		{"webhook and registry disagree", []string{name + ":latest"}, digestA, fakeRegistry{digest: digestB}, nil, "", 1},
		{"registry error keeps the webhook digest", []string{name + ":latest"}, digestA, fakeRegistry{err: errors.New("down")}, nil, digestA, 1},
		{"registry error without webhook digest", []string{name + ":latest"}, "", fakeRegistry{err: errors.New("down")}, nil, "", 1},
		{"image nobody uses", []string{"ghcr.io/org/other:latest"}, "", fakeRegistry{digest: digestA}, nil, "", 0},
		{"tracked images unavailable", nil, "", fakeRegistry{digest: digestA}, errors.New("down"), "", 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			providers := &fakeProviders{images: tc.tracked, err: tc.tracksErr}
			reg := tc.registry
			err := New(providers, &reg).Submit(types.Event{Repository: types.Repository{Name: name, Tag: "latest", Digest: tc.webhook}})
			if err != nil || len(providers.submitted) != 1 {
				t.Fatalf("submitted=%d, err=%v", len(providers.submitted), err)
			}
			if got := providers.submitted[0].Repository.Digest; got != tc.want {
				t.Errorf("digest %q, want %q", got, tc.want)
			}
			if len(reg.calls) != tc.wantCalls {
				t.Fatalf("registry calls: %v", reg.calls)
			}
			for _, opts := range reg.calls {
				if opts.Registry != "https://ghcr.io" || opts.Name != "org/app" || opts.Tag != "latest" {
					t.Errorf("unexpected lookup %+v", opts)
				}
			}
		})
	}
}

func TestSubmitDoesNotWaitForASlowRegistry(t *testing.T) {
	providers := &fakeProviders{images: []string{"ghcr.io/org/app:latest"}}
	reg := &fakeRegistry{digest: digestA, block: make(chan struct{})}
	defer close(reg.block)
	p := New(providers, reg)
	p.timeout = 20 * time.Millisecond
	if err := p.Submit(types.Event{Repository: types.Repository{Name: "ghcr.io/org/app", Tag: "latest"}}); err != nil {
		t.Fatal(err)
	}
	if len(providers.submitted) != 1 || providers.submitted[0].Repository.Digest != "" {
		t.Fatalf("submitted: %+v", providers.submitted)
	}
}
