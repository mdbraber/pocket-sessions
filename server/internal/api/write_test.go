package api

import (
	"bytes"
	"context"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"

	"github.com/mdbraber/pocket-sessions-server/internal/pc"
	"github.com/mdbraber/pocket-sessions-server/internal/store"
)

type recordingPusher struct {
	nopPusher
	mu      sync.Mutex
	devices [][]store.Device
}

func (p *recordingPusher) NotifyChanged(userID, cursor int64, devices []store.Device) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.devices = append(p.devices, devices)
}

// A queue write through the API advances the nudge before it pushes: devices
// refresh from Pocket Casts on a push only when the nudge moved. The nudge
// names the writing device, which is also left out of the push.
func TestUpNextChangeBumpsNudgeBeforeFanOut(t *testing.T) {
	oldFetch, oldChange := fetchUpNext, changeUpNext
	defer func() { fetchUpNext, changeUpNext = oldFetch, oldChange }()
	fetchUpNext = func(ctx context.Context, token, device string) (pc.UpNext, error) { return pc.UpNext{}, nil }

	s, st := relayTestServer(t)
	pusher := &recordingPusher{}
	s.pusher = pusher
	if err := st.SetPCLink(1, store.PCLink{AccessToken: "pc-access"}); err != nil {
		t.Fatal(err)
	}
	for _, id := range []string{"phone", "ipad"} {
		if err := st.RegisterDevice(1, id, "apns-"+id, "sandbox"); err != nil {
			t.Fatal(err)
		}
	}
	// The nudge must already be advanced when the push goes out.
	changeUpNext = func(ctx context.Context, token, device string, action pc.QueueAction, episode, title, podcast string, modified int64) (pc.UpNext, error) {
		if changes, _ := st.ChangesSince(1, 0); changes.Nudge != nil {
			t.Error("nudge advanced before the write succeeded")
		}
		return pc.UpNext{}, nil
	}

	req := httptest.NewRequest(http.MethodPost, "/api/v1/up-next", bytes.NewReader([]byte(`{"action":"play_next","episodeUuid":"ep-1"}`)))
	req.Header.Set("X-Device-Id", "phone")
	rec := httptest.NewRecorder()
	s.handleUpNextChange(rec, req, 1)
	if rec.Code != http.StatusOK {
		t.Fatalf("status %d: %s", rec.Code, rec.Body.String())
	}

	changes, err := st.ChangesSince(1, 0)
	if err != nil {
		t.Fatal(err)
	}
	if changes.Nudge == nil || changes.Nudge.Seq != 1 || changes.Nudge.DeviceID != "phone" {
		t.Fatalf("nudge = %+v, want seq 1 from phone", changes.Nudge)
	}
	pusher.mu.Lock()
	defer pusher.mu.Unlock()
	if len(pusher.devices) != 1 || len(pusher.devices[0]) != 1 || pusher.devices[0][0].DeviceID != "ipad" {
		t.Fatalf("fan-out = %+v, want one push to the ipad only", pusher.devices)
	}

	// A failed write nudges nobody.
	changeUpNext = func(ctx context.Context, token, device string, action pc.QueueAction, episode, title, podcast string, modified int64) (pc.UpNext, error) {
		return pc.UpNext{}, context.DeadlineExceeded
	}
	rec = httptest.NewRecorder()
	s.handleUpNextChange(rec, httptest.NewRequest(http.MethodPost, "/api/v1/up-next", bytes.NewReader([]byte(`{"action":"play_next","episodeUuid":"ep-1"}`))), 1)
	if changes, _ := st.ChangesSince(1, 0); rec.Code != http.StatusBadGateway || changes.Nudge.Seq != 1 {
		t.Errorf("failed write: status %d nudge %+v", rec.Code, changes.Nudge)
	}
}
