package api

import (
	"bytes"
	"compress/gzip"
	"context"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/mdbraber/pocket-sessions-server/internal/pc"
	"github.com/mdbraber/pocket-sessions-server/internal/store"
)

func relayTestServer(t *testing.T) (*Server, *store.Store) {
	t.Helper()
	st, err := store.Open(filepath.Join(t.TempDir(), "test.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	if err := st.EnsureBootstrapUser("tok-relay"); err != nil {
		t.Fatal(err)
	}
	return &Server{store: st, logger: slog.Default()}, st
}

// The relay must gate on X-PCS-Proxy-Token, forward bytes untouched, and
// observe /user/sync/update request records into the replica.
func TestRelayGateForwardObserve(t *testing.T) {
	var upstreamSaw []byte
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		upstreamSaw, _ = io.ReadAll(r.Body)
		if r.Header.Get("X-PCS-Proxy-Token") != "" {
			t.Error("proxy token leaked upstream")
		}
		if r.Header.Get("Authorization") != "Bearer pc-token" {
			t.Errorf("authorization not forwarded: %q", r.Header.Get("Authorization"))
		}
		w.Header().Set("Content-Type", "application/octet-stream")
		_, _ = w.Write([]byte("upstream-response"))
	}))
	defer upstream.Close()
	oldUpstream := relayUpstream
	relayUpstream = upstream.URL
	defer func() { relayUpstream = oldUpstream }()

	s, st := relayTestServer(t)

	// A real SyncUpdateRequest body with one episode record attached.
	body := pc.BuildProgressPushForTest("dev", pc.EpisodeProgress{
		EpisodeUUID: "ep-1", PodcastUUID: "pod-1",
		PlayedUpTo: 77, PlayingStatus: 2, Duration: 500,
	}, 1_700_000_000_000, 9)

	// No proxy token → 401, nothing forwarded.
	req := httptest.NewRequest(http.MethodPost, "/pcapi/user/sync/update", bytes.NewReader(body))
	rec := httptest.NewRecorder()
	s.handleRelay(rec, req)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("no token: status %d", rec.Code)
	}

	// Valid token → forwarded verbatim, response relayed, records observed.
	req = httptest.NewRequest(http.MethodPost, "/pcapi/user/sync/update", bytes.NewReader(body))
	req.Header.Set("X-PCS-Proxy-Token", "tok-relay")
	req.Header.Set("Authorization", "Bearer pc-token")
	rec = httptest.NewRecorder()
	s.handleRelay(rec, req)
	if rec.Code != http.StatusOK || rec.Body.String() != "upstream-response" {
		t.Fatalf("relay: status %d body %q", rec.Code, rec.Body.String())
	}
	if !bytes.Equal(upstreamSaw, body) {
		t.Error("request bytes not forwarded verbatim")
	}

	// Observation is async; poll briefly for the replica row.
	deadline := time.Now().Add(2 * time.Second)
	for {
		status, err := st.ReplicaStatus(1)
		if err != nil {
			t.Fatal(err)
		}
		if status.Episodes == 1 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("replica not fed from relay request: %+v", status)
		}
		time.Sleep(20 * time.Millisecond)
	}
}

type pollRecorder struct {
	mu    sync.Mutex
	calls int
	// When set, ObserveAppRecords waits on it — a watcher stuck behind PC.
	blockObserve chan struct{}
	observed     int
}

func (p *pollRecorder) PollUser(ctx context.Context, userID int64) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.calls++
	return nil
}

func (p *pollRecorder) ReplayIndexed(ctx context.Context, userID int64) (int, error) {
	return 0, nil
}

func (p *pollRecorder) WithUserLock(userID int64, fn func() error) error {
	return fn()
}

func (p *pollRecorder) BeginExternalWrite(userID int64, episodeUUIDs []string) func() {
	return func() {}
}

func (p *pollRecorder) ObserveAppRecords(userID int64, episodes []pc.EpisodeProgress) error {
	p.mu.Lock()
	block := p.blockObserve
	p.observed++
	p.mu.Unlock()
	if block != nil {
		<-block
	}
	return nil
}

func (p *pollRecorder) count() int {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.calls
}

// A relayed sync must trigger exactly one watcher poll per debounce window —
// that's what makes hooks push-driven when the app routes through the relay.
func TestRelayTriggersDebouncedPoll(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
	}))
	defer upstream.Close()
	oldUpstream := relayUpstream
	relayUpstream = upstream.URL
	defer func() { relayUpstream = oldUpstream }()

	s, _ := relayTestServer(t)
	poller := &pollRecorder{}
	s.progress = poller

	for range 3 {
		req := httptest.NewRequest(http.MethodPost, "/pcapi/user/sync/update", bytes.NewReader(nil))
		req.Header.Set("X-PCS-Proxy-Token", "tok-relay")
		rec := httptest.NewRecorder()
		s.handleRelay(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("relay status %d", rec.Code)
		}
	}

	deadline := time.Now().Add(2 * time.Second)
	for poller.count() == 0 && time.Now().Before(deadline) {
		time.Sleep(20 * time.Millisecond)
	}
	// The leading edge fires once, immediately.
	if got := poller.count(); got != 1 {
		t.Fatalf("leading polls = %d, want 1", got)
	}
	// After the session goes quiet, the trailing sweep fires exactly once —
	// three rapid syncs total two polls, and the trailing one is what sees
	// the batches the leading poll raced.
	deadline = time.Now().Add(9 * time.Second)
	for poller.count() < 2 && time.Now().Before(deadline) {
		time.Sleep(100 * time.Millisecond)
	}
	if got := poller.count(); got != 2 {
		t.Errorf("total polls = %d, want 2 (leading + trailing)", got)
	}
}

// The passthrough must stay compressed for the client while observation
// parses plain: an upstream gzip response reaches the app byte-identical
// (with its Content-Encoding header) AND lands in the replica decoded.
func TestRelayCompressedPassthroughPlainObservation(t *testing.T) {
	// A minimal SyncUpdateResponse: {1: lastModified, 2: Record{2: SyncUserEpisode{1: uuid}}}
	episode := []byte{0x0a, 0x05, 'e', 'p', '-', 'g', 'z'} // field1 uuid "ep-gz"
	record := append([]byte{0x12, byte(len(episode))}, episode...)
	plain := append([]byte{0x08, 0x2a}, append([]byte{0x12, byte(len(record))}, record...)...)

	var gz bytes.Buffer
	zw := gzip.NewWriter(&gz)
	if _, err := zw.Write(plain); err != nil {
		t.Fatal(err)
	}
	zw.Close()

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Accept-Encoding") != "gzip" {
			t.Errorf("upstream negotiation not constrained to gzip: %q", r.Header.Get("Accept-Encoding"))
		}
		w.Header().Set("Content-Encoding", "gzip")
		w.Header().Set("Content-Type", "application/octet-stream")
		_, _ = w.Write(gz.Bytes())
	}))
	defer upstream.Close()
	oldUpstream := relayUpstream
	relayUpstream = upstream.URL
	defer func() { relayUpstream = oldUpstream }()

	s, st := relayTestServer(t)

	req := httptest.NewRequest(http.MethodPost, "/pcapi/user/sync/update", bytes.NewReader(nil))
	req.Header.Set("X-PCS-Proxy-Token", "tok-relay")
	req.Header.Set("Accept-Encoding", "gzip, deflate, br")
	rec := httptest.NewRecorder()
	s.handleRelay(rec, req)

	if rec.Code != http.StatusOK {
		t.Fatalf("status %d", rec.Code)
	}
	if rec.Header().Get("Content-Encoding") != "gzip" {
		t.Error("Content-Encoding not forwarded to client")
	}
	if !bytes.Equal(rec.Body.Bytes(), gz.Bytes()) {
		t.Error("compressed body not byte-identical through the relay")
	}

	deadline := time.Now().Add(2 * time.Second)
	for {
		if found, _ := st.ReplicaEpisode(1, "ep-gz"); found {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("gzip response was not observed into the replica")
		}
		time.Sleep(20 * time.Millisecond)
	}
}

// A body over the cap is refused, never truncated and forwarded, and a
// redirect from upstream reaches the client instead of being followed.
func TestRelayOversizeAndRedirect(t *testing.T) {
	forwarded := false
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		forwarded = true
		if r.Header.Get("Cookie") != "" || r.Header.Get("X-Forwarded-For") != "" {
			t.Error("cookie or client address forwarded upstream")
		}
		http.Redirect(w, r, "https://elsewhere.example/", http.StatusFound)
	}))
	defer upstream.Close()
	oldUpstream, oldCap := relayUpstream, relayBodyCap
	relayUpstream, relayBodyCap = upstream.URL, 16
	defer func() { relayUpstream, relayBodyCap = oldUpstream, oldCap }()

	s, _ := relayTestServer(t)

	req := httptest.NewRequest(http.MethodPost, "/pcapi/user/sync/update", bytes.NewReader(make([]byte, 17)))
	req.Header.Set("X-PCS-Proxy-Token", "tok-relay")
	rec := httptest.NewRecorder()
	s.handleRelay(rec, req)
	if rec.Code != http.StatusRequestEntityTooLarge || forwarded {
		t.Fatalf("oversize: status %d, forwarded %v", rec.Code, forwarded)
	}

	req = httptest.NewRequest(http.MethodPost, "/pcapi/user/sync/update", bytes.NewReader([]byte("small")))
	req.Header.Set("X-PCS-Proxy-Token", "tok-relay")
	req.Header.Set("Cookie", "a=b")
	req.Header.Set("X-Forwarded-For", "203.0.113.9")
	rec = httptest.NewRecorder()
	s.handleRelay(rec, req)
	if rec.Code != http.StatusFound || rec.Header().Get("Location") != "https://elsewhere.example/" {
		t.Fatalf("redirect: status %d location %q", rec.Code, rec.Header().Get("Location"))
	}
}

// A slow observer must never hold a relayed request: the handler returns (and
// gives its relay slot back) while the watcher is stuck, and once the queue
// is full further exchanges are dropped, not waited for.
func TestRelayNeverWaitsForObserver(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte("ok"))
	}))
	defer upstream.Close()
	oldUpstream, oldWorkers, oldLen := relayUpstream, observeWorkers, observeQueueLen
	relayUpstream, observeWorkers, observeQueueLen = upstream.URL, 1, 2
	defer func() { relayUpstream, observeWorkers, observeQueueLen = oldUpstream, oldWorkers, oldLen }()

	s, _ := relayTestServer(t)
	poller := &pollRecorder{blockObserve: make(chan struct{})}
	s.progress = poller
	defer close(poller.blockObserve)

	body := pc.BuildProgressPushForTest("dev", pc.EpisodeProgress{
		EpisodeUUID: "ep-1", PodcastUUID: "pod-1", PlayedUpTo: 77, PlayingStatus: 2, Duration: 500,
	}, 1_700_000_000_000, 9)

	// One exchange occupies the only worker, two fill the queue, the rest
	// don't fit. Every request must still come back promptly.
	for i := range 6 {
		done := make(chan int, 1)
		go func() {
			req := httptest.NewRequest(http.MethodPost, "/pcapi/user/sync/update", bytes.NewReader(body))
			req.Header.Set("X-PCS-Proxy-Token", "tok-relay")
			rec := httptest.NewRecorder()
			s.handleRelay(rec, req)
			done <- rec.Code
		}()
		select {
		case code := <-done:
			if code != http.StatusOK {
				t.Fatalf("request %d: status %d", i, code)
			}
		case <-time.After(5 * time.Second):
			t.Fatalf("request %d waited for the observer", i)
		}
	}
	if len(relaySlots) != 0 {
		t.Errorf("relay slots still held: %d", len(relaySlots))
	}
	poller.mu.Lock()
	observed := poller.observed
	poller.mu.Unlock()
	if observed > 1 {
		t.Errorf("observer ran %d exchanges at once with one worker", observed)
	}
	s.observe.mu.Lock()
	queued := len(s.observe.jobs)
	s.observe.mu.Unlock()
	if queued > 2 {
		t.Errorf("queue holds %d jobs, cap is 2", queued)
	}
}

// The response reaches the client while upstream is still sending: the first
// chunk is on the wire before the last one exists.
func TestRelayStreamsResponse(t *testing.T) {
	finish := make(chan struct{})
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte("first-"))
		w.(http.Flusher).Flush()
		<-finish
		_, _ = w.Write([]byte("last"))
	}))
	defer upstream.Close()
	oldUpstream := relayUpstream
	relayUpstream = upstream.URL
	defer func() { relayUpstream = oldUpstream }()

	s, _ := relayTestServer(t)
	front := httptest.NewServer(http.HandlerFunc(s.handleRelay))
	defer front.Close()

	req, _ := http.NewRequest(http.MethodPost, front.URL+"/pcapi/user/sync/update", nil)
	req.Header.Set("X-PCS-Proxy-Token", "tok-relay")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		close(finish)
		t.Fatal(err)
	}
	defer resp.Body.Close()
	first := make([]byte, 6)
	got := make(chan error, 1)
	go func() { _, err := io.ReadFull(resp.Body, first); got <- err }()
	select {
	case err := <-got:
		if err != nil || string(first) != "first-" {
			t.Errorf("first chunk = %q err=%v", first, err)
		}
	case <-time.After(5 * time.Second):
		t.Error("first chunk was held back until upstream finished")
	}
	close(finish)
	rest, _ := io.ReadAll(resp.Body)
	if string(rest) != "last" {
		t.Errorf("rest = %q", rest)
	}
}

// A response larger than the observer's cap still reaches the client whole;
// only the observation is skipped.
func TestRelayOverCapResponsePassesThrough(t *testing.T) {
	big := bytes.Repeat([]byte("x"), 100)
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write(big)
	}))
	defer upstream.Close()
	oldUpstream, oldCap := relayUpstream, relayBodyCap
	relayUpstream, relayBodyCap = upstream.URL, 16
	defer func() { relayUpstream, relayBodyCap = oldUpstream, oldCap }()

	s, _ := relayTestServer(t)
	req := httptest.NewRequest(http.MethodPost, "/pcapi/user/sync/update", nil)
	req.Header.Set("X-PCS-Proxy-Token", "tok-relay")
	rec := httptest.NewRecorder()
	s.handleRelay(rec, req)
	if rec.Code != http.StatusOK || !bytes.Equal(rec.Body.Bytes(), big) {
		t.Fatalf("status %d, %d bytes", rec.Code, rec.Body.Len())
	}
}

// The nudge's poll goes through the relay's debounce: a sync through the
// relay followed by the app's nudge is one leading and one trailing poll, not
// three.
func TestNudgeSharesRelayDebounce(t *testing.T) {
	s, _ := relayTestServer(t)
	s.pusher = nopPusher{}
	poller := &pollRecorder{}
	s.progress = poller

	s.triggerRelayPoll(1) // the relayed sync
	rec := httptest.NewRecorder()
	s.handleNudge(rec, httptest.NewRequest(http.MethodPost, "/session/v1/nudge", nil), 1)
	if rec.Code != http.StatusNoContent {
		t.Fatalf("nudge status %d", rec.Code)
	}
	time.Sleep(500 * time.Millisecond)
	if got := poller.count(); got != 1 {
		t.Fatalf("polls right after sync+nudge = %d, want 1 (the leading one)", got)
	}
	deadline := time.Now().Add(9 * time.Second)
	for poller.count() < 2 && time.Now().Before(deadline) {
		time.Sleep(100 * time.Millisecond)
	}
	time.Sleep(300 * time.Millisecond)
	if got := poller.count(); got != 2 {
		t.Errorf("total polls = %d, want 2", got)
	}
}
