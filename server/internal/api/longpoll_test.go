package api

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/mdbraber/pocket-sessions-server/internal/pc"
	"github.com/mdbraber/pocket-sessions-server/internal/push"
	"github.com/mdbraber/pocket-sessions-server/internal/store"
)

type nopPusher struct{}

func (nopPusher) NotifyChanged(int64, int64, []store.Device)                   {}
func (nopPusher) NotifyNewEpisodes(int64, []push.EpisodeAlert, []store.Device) {}
func (nopPusher) NotifyEpisodeRecovery(int64, []push.EpisodeRef, []store.Device) {
}

func getChanges(s *Server, query string) (*httptest.ResponseRecorder, store.Changes) {
	rec := httptest.NewRecorder()
	s.handleGetChanges(rec, httptest.NewRequest(http.MethodGet, "/session/v1/changes?"+query, nil), 1)
	var out store.Changes
	_ = json.Unmarshal(rec.Body.Bytes(), &out)
	return rec, out
}

func postChanges(t *testing.T, s *Server, body string) int64 {
	t.Helper()
	rec := httptest.NewRecorder()
	s.handlePostChanges(rec, httptest.NewRequest(http.MethodPost, "/session/v1/changes", bytes.NewReader([]byte(body))), 1)
	if rec.Code != http.StatusOK {
		t.Fatalf("post changes: %d %s", rec.Code, rec.Body.String())
	}
	var out map[string]int64
	_ = json.Unmarshal(rec.Body.Bytes(), &out)
	return out["cursor"]
}

// Without `wait` the endpoint answers at once, exactly as it always has —
// the shipped app never sends the parameter.
func TestGetChangesWithoutWaitAnswersAtOnce(t *testing.T) {
	s, _ := relayTestServer(t)
	s.pusher = nopPusher{}
	cursor := postChanges(t, s, `{"sessions":[{"uuid":"a","updatedAt":1,"payload":{"v":1}}]}`)

	start := time.Now()
	rec, out := getChanges(s, "since=0")
	if rec.Code != http.StatusOK || out.Cursor != cursor || len(out.Sessions) != 1 {
		t.Fatalf("since=0: %d %s", rec.Code, rec.Body.String())
	}
	// Nothing new: still immediate, and the body is the bare cursor.
	rec, _ = getChanges(s, "since="+jsonInt(cursor))
	if got := bytes.TrimSpace(rec.Body.Bytes()); string(got) != `{"cursor":`+jsonInt(cursor)+`}` {
		t.Errorf("nothing-new body = %s", got)
	}
	if time.Since(start) > 2*time.Second {
		t.Error("plain fetch waited")
	}
}

func jsonInt(v int64) string { b, _ := json.Marshal(v); return string(b) }

// A waiting fetch returns as soon as another device posts a change, with
// that change in it.
func TestGetChangesLongPollWakesOnChange(t *testing.T) {
	s, _ := relayTestServer(t)
	s.pusher = nopPusher{}
	cursor := postChanges(t, s, `{"sessions":[{"uuid":"a","updatedAt":1,"payload":{"v":1}}]}`)

	type result struct {
		out     store.Changes
		elapsed time.Duration
	}
	done := make(chan result, 1)
	start := time.Now()
	go func() {
		_, out := getChanges(s, "since="+jsonInt(cursor)+"&wait=20")
		done <- result{out, time.Since(start)}
	}()
	select {
	case <-done:
		t.Fatal("long poll answered with nothing new")
	case <-time.After(300 * time.Millisecond):
	}
	next := postChanges(t, s, `{"sessions":[{"uuid":"b","updatedAt":2,"payload":{"v":2}}]}`)
	select {
	case r := <-done:
		if r.out.Cursor != next || len(r.out.Sessions) != 1 || r.out.Sessions[0].UUID != "b" {
			t.Errorf("woken response = %+v", r.out)
		}
		if r.elapsed > 5*time.Second {
			t.Errorf("woke after %v", r.elapsed)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("long poll was not woken by the change")
	}
}

// A nudge wakes a waiting fetch too (it rides every response), and a wait
// that sees nothing ends with the ordinary nothing-new answer.
func TestGetChangesLongPollNudgeAndTimeout(t *testing.T) {
	s, _ := relayTestServer(t)
	s.pusher = nopPusher{}
	oldMax := longPollMax
	longPollMax = 300 * time.Millisecond
	defer func() { longPollMax = oldMax }()

	start := time.Now()
	rec, out := getChanges(s, "since=0&wait=25")
	if rec.Code != http.StatusOK || out.Cursor != 0 || out.Nudge != nil {
		t.Fatalf("timeout response: %d %s", rec.Code, rec.Body.String())
	}
	if elapsed := time.Since(start); elapsed < 250*time.Millisecond || elapsed > 3*time.Second {
		t.Errorf("capped wait took %v", elapsed)
	}

	longPollMax = 20 * time.Second
	done := make(chan store.Changes, 1)
	go func() {
		_, out := getChanges(s, "since=0&wait=20")
		done <- out
	}()
	time.Sleep(200 * time.Millisecond)
	rec = httptest.NewRecorder()
	s.handleNudge(rec, httptest.NewRequest(http.MethodPost, "/session/v1/nudge", nil), 1)
	select {
	case out := <-done:
		if out.Nudge == nil || out.Nudge.Seq != 1 {
			t.Errorf("woken by nudge without it: %+v", out)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("nudge did not wake the long poll")
	}
	// A client that names the nudge it last saw is answered at once when a
	// newer one exists.
	start = time.Now()
	if _, out := getChanges(s, "since=0&wait=20&nudge=0"); out.Nudge == nil || time.Since(start) > 2*time.Second {
		t.Errorf("stale nudge not answered at once: %+v after %v", out, time.Since(start))
	}
}

// A client that goes away stops waiting.
func TestGetChangesLongPollClientGone(t *testing.T) {
	s, _ := relayTestServer(t)
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		rec := httptest.NewRecorder()
		s.handleGetChanges(rec, httptest.NewRequest(http.MethodGet, "/session/v1/changes?since=0&wait=20", nil).WithContext(ctx), 1)
		close(done)
	}()
	time.Sleep(100 * time.Millisecond)
	cancel()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("handler kept waiting after the client left")
	}
	s.changes.mu.Lock()
	defer s.changes.mu.Unlock()
	if len(s.changes.waiting) != 0 {
		t.Errorf("waiter not released: %v", s.changes.waiting)
	}
}

// The three mirror documents are fetched side by side, and an expired token
// is renewed once for all of them.
func TestFetchMirrorConcurrentAndRetriesOnlyFailures(t *testing.T) {
	oldUp, oldHist, oldPods := fetchUpNext, fetchHistory, fetchPodcasts
	defer func() { fetchUpNext, fetchHistory, fetchPodcasts = oldUp, oldHist, oldPods }()

	var inFlight, peak, historyCalls atomic.Int32
	var gate sync.WaitGroup
	gate.Add(3)
	enter := func() {
		n := inFlight.Add(1)
		for {
			p := peak.Load()
			if n <= p || peak.CompareAndSwap(p, n) {
				break
			}
		}
		gate.Done()
		gate.Wait() // returns only once all three are in flight together
		inFlight.Add(-1)
	}
	fetchUpNext = func(ctx context.Context, token, device string) (pc.UpNext, error) {
		enter()
		return pc.UpNext{}, errors.New("expired")
	}
	fetchHistory = func(ctx context.Context, token string) (pc.History, error) {
		enter()
		historyCalls.Add(1)
		return pc.History{}, nil
	}
	fetchPodcasts = func(ctx context.Context, token string) (pc.PodcastList, error) {
		enter()
		return pc.PodcastList{}, nil
	}
	finished := make(chan mirrorDocs, 1)
	go func() { finished <- fetchMirror(context.Background(), "tok", mirrorDocs{}) }()
	var docs mirrorDocs
	select {
	case docs = <-finished:
	case <-time.After(5 * time.Second):
		t.Fatal("mirror fetches ran one after another")
	}
	if peak.Load() != 3 || docs.upNextErr == nil || docs.historyErr != nil {
		t.Fatalf("peak=%d docs=%+v", peak.Load(), docs)
	}

	// The retry after a token renewal repeats only the fetch that failed.
	fetchUpNext = func(ctx context.Context, token, device string) (pc.UpNext, error) { return pc.UpNext{}, nil }
	fetchHistory = func(ctx context.Context, token string) (pc.History, error) {
		historyCalls.Add(1)
		return pc.History{}, nil
	}
	docs = fetchMirror(context.Background(), "tok2", docs)
	if docs.upNextErr != nil || historyCalls.Load() != 1 {
		t.Errorf("retry: upNextErr=%v historyCalls=%d", docs.upNextErr, historyCalls.Load())
	}
}
