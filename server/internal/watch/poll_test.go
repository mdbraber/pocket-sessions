package watch

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/mdbraber/pocket-sessions-server/internal/hooks"
	"github.com/mdbraber/pocket-sessions-server/internal/pc"
	"github.com/mdbraber/pocket-sessions-server/internal/push"
	"github.com/mdbraber/pocket-sessions-server/internal/store"
)

func pollTestWatcher(t *testing.T) (*ProgressWatcher, *store.Store) {
	t.Helper()
	st, err := store.Open(filepath.Join(t.TempDir(), "test.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	if err := st.EnsureBootstrapUser(""); err != nil {
		t.Fatal(err)
	}
	if err := st.SetPCLink(1, store.PCLink{AccessToken: "pc-access"}); err != nil {
		t.Fatal(err)
	}
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	runner := hooks.New("", time.Second, logger, []string{"http://127.0.0.1:1"}, "")
	return NewProgressWatcher(st, runner, logger, 30, ""), st
}

func record(uuid string, position int64) pc.EpisodeProgress {
	return pc.EpisodeProgress{EpisodeUUID: uuid, PodcastUUID: "p1", PlayedUpTo: position, HasPlayedUpTo: true,
		PlayingStatus: pc.StatusInProgress, Archived: -1, Starred: -1}
}

func queuedEvents(t *testing.T, st *store.Store) []hooks.Event {
	t.Helper()
	pending, err := st.PendingHookEvents(100)
	if err != nil {
		t.Fatal(err)
	}
	var out []hooks.Event
	for _, p := range pending {
		var e hooks.Event
		_ = json.Unmarshal(p.Payload, &e)
		out = append(out, e)
	}
	return out
}

// A poll waiting on Pocket Casts holds nothing an observer needs: the app's
// upload is classified while the fetch is still in the air. And the fetch,
// when it lands, must not undo it — its record for that episode predates the
// upload, so it is left for the next poll and the cursor stays put.
func TestObserverDoesNotWaitForPollFetch(t *testing.T) {
	w, st := pollTestWatcher(t)
	if err := st.SetProgressCursor(1, 1_000_000_000); err != nil {
		t.Fatal(err)
	}
	if err := st.SaveEpisodeProgress(1, []store.EpisodeProgress{
		{EpisodeUUID: "e1", PodcastUUID: "p1", PlayedUpTo: 100, PlayingStatus: pc.StatusInProgress},
		{EpisodeUUID: "e2", PodcastUUID: "p1", PlayedUpTo: 100, PlayingStatus: pc.StatusInProgress},
	}); err != nil {
		t.Fatal(err)
	}

	fetching, release := make(chan struct{}), make(chan struct{})
	var fetchFrom int64
	w.fetch = func(ctx context.Context, token, device string, from int64) (pc.ProgressSync, error) {
		fetchFrom = from
		close(fetching)
		<-release
		// What PC held when the fetch began: e1 before the app's upload, and
		// a genuine change to e2.
		return pc.ProgressSync{LastModified: 2_000_000_000, Episodes: []pc.EpisodeProgress{record("e1", 120), record("e2", 400)}}, nil
	}
	pollDone := make(chan error, 1)
	go func() { pollDone <- w.PollUser(context.Background(), 1) }()
	<-fetching

	observed := make(chan error, 1)
	go func() { observed <- w.ObserveAppRecords(1, []pc.EpisodeProgress{record("e1", 500)}) }()
	select {
	case err := <-observed:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("observer waited for the poll's fetch")
	}
	// WithUserLock is free too (playback write-through decides under it).
	locked := make(chan struct{})
	go func() { _ = w.WithUserLock(1, func() error { close(locked); return nil }) }()
	select {
	case <-locked:
	case <-time.After(3 * time.Second):
		t.Fatal("user lock held across the fetch")
	}
	if events := queuedEvents(t, st); len(events) != 1 || events[0].EpisodeUUID != "e1" || events[0].PlayedUpTo != 500 {
		t.Fatalf("events after the upload = %+v", events)
	}
	if found, _ := st.ReplicaEpisode(1, "e1"); !found {
		t.Error("upload not merged into the replica")
	}

	close(release)
	if err := <-pollDone; err != nil {
		t.Fatal(err)
	}
	if fetchFrom != 1_000_000_000-cursorOverlapMS {
		t.Errorf("fetched from %d", fetchFrom)
	}
	baseline, _ := st.AllEpisodeProgress(1)
	if baseline["e1"].PlayedUpTo != 500 {
		t.Errorf("stale fetch overwrote the upload: e1 at %d", baseline["e1"].PlayedUpTo)
	}
	if baseline["e2"].PlayedUpTo != 400 {
		t.Errorf("the rest of the fetch was not applied: e2 at %d", baseline["e2"].PlayedUpTo)
	}
	events := queuedEvents(t, st)
	if len(events) != 2 || events[1].EpisodeUUID != "e2" || events[1].PlayedUpTo != 400 {
		t.Fatalf("events after the poll = %+v (want e1@500 then e2@400, nothing backwards)", events)
	}
	if cursor, _ := st.ProgressCursor(1); cursor != 1_000_000_000 {
		t.Errorf("cursor advanced to %d past a record that was held back", cursor)
	}

	// The next poll sees PC with the upload in it: nothing new, cursor moves.
	w.fetch = func(ctx context.Context, token, device string, from int64) (pc.ProgressSync, error) {
		return pc.ProgressSync{LastModified: 2_000_000_000, Episodes: []pc.EpisodeProgress{record("e1", 500), record("e2", 400)}}, nil
	}
	if err := w.PollUser(context.Background(), 1); err != nil {
		t.Fatal(err)
	}
	if cursor, _ := st.ProgressCursor(1); cursor != 2_000_000_000 {
		t.Errorf("cursor = %d after a clean poll", cursor)
	}
	if events := queuedEvents(t, st); len(events) != 2 {
		t.Errorf("clean poll queued more events: %+v", events)
	}
}

// While a write-through to PC is in flight, polls leave its episode alone:
// PC's pre-write state must not be diffed against (or saved over) a baseline
// that is about to move.
func TestPollHoldsEpisodesBeingWritten(t *testing.T) {
	w, st := pollTestWatcher(t)
	if err := st.SetProgressCursor(1, 1_000_000_000); err != nil {
		t.Fatal(err)
	}
	if err := st.SaveEpisodeProgress(1, []store.EpisodeProgress{{EpisodeUUID: "e1", PodcastUUID: "p1", PlayedUpTo: 100, PlayingStatus: pc.StatusInProgress}}); err != nil {
		t.Fatal(err)
	}
	pcPosition := int64(100)
	w.fetch = func(ctx context.Context, token, device string, from int64) (pc.ProgressSync, error) {
		return pc.ProgressSync{LastModified: from + cursorOverlapMS + 1000, Episodes: []pc.EpisodeProgress{record("e1", pcPosition)}}, nil
	}

	done := w.BeginExternalWrite(1, []string{"e1"})
	pcPosition = 300 // some other device, mid-write: not ours to judge yet
	if err := w.PollUser(context.Background(), 1); err != nil {
		t.Fatal(err)
	}
	if events := queuedEvents(t, st); len(events) != 0 {
		t.Fatalf("poll diffed an episode being written: %+v", events)
	}
	if cursor, _ := st.ProgressCursor(1); cursor != 1_000_000_000 {
		t.Errorf("cursor moved to %d", cursor)
	}
	// The write lands: PC and the baseline both say 900.
	pcPosition = 900
	_ = w.WithUserLock(1, func() error {
		return st.SaveEpisodeProgress(1, []store.EpisodeProgress{{EpisodeUUID: "e1", PodcastUUID: "p1", PlayedUpTo: 900, PlayingStatus: pc.StatusInProgress}})
	})
	done()
	if err := w.PollUser(context.Background(), 1); err != nil {
		t.Fatal(err)
	}
	if events := queuedEvents(t, st); len(events) != 0 {
		t.Errorf("PC's echo of the write fired a hook: %+v", events)
	}
	if cursor, _ := st.ProgressCursor(1); cursor <= 1_000_000_000 {
		t.Error("cursor did not advance once the write was done")
	}
	st2 := w.user(1)
	st2.mu.Lock()
	defer st2.mu.Unlock()
	if len(st2.inFlight) != 0 || len(st2.touched) != 0 {
		t.Errorf("bookkeeping left behind: inFlight=%v touched=%v", st2.inFlight, st2.touched)
	}
}

// Polls for one user still take turns, and a failed fetch changes nothing.
func TestPollsDoNotOverlap(t *testing.T) {
	w, st := pollTestWatcher(t)
	if err := st.SetProgressCursor(1, 1_000_000_000); err != nil {
		t.Fatal(err)
	}
	var mu sync.Mutex
	inFlight, peak := 0, 0
	w.fetch = func(ctx context.Context, token, device string, from int64) (pc.ProgressSync, error) {
		mu.Lock()
		inFlight++
		peak = max(peak, inFlight)
		mu.Unlock()
		time.Sleep(20 * time.Millisecond)
		mu.Lock()
		inFlight--
		mu.Unlock()
		return pc.ProgressSync{LastModified: from + cursorOverlapMS + 1, Episodes: []pc.EpisodeProgress{record("e1", 100)}}, nil
	}
	var wg sync.WaitGroup
	for range 5 {
		wg.Go(func() { _ = w.PollUser(context.Background(), 1) })
	}
	wg.Wait()
	if peak != 1 {
		t.Errorf("%d polls fetched at once", peak)
	}
	if events := queuedEvents(t, st); len(events) != 1 {
		t.Errorf("events = %+v, want the one first sighting", events)
	}

	before, _ := st.ProgressCursor(1)
	w.fetch = func(context.Context, string, string, int64) (pc.ProgressSync, error) {
		return pc.ProgressSync{}, errors.New("pc down")
	}
	if err := w.PollUser(context.Background(), 1); err == nil {
		t.Error("failed fetch reported no error")
	}
	if after, _ := st.ProgressCursor(1); after != before {
		t.Errorf("cursor moved on a failed fetch: %d → %d", before, after)
	}
}

type countingPusher struct {
	mu     sync.Mutex
	alerts []push.EpisodeAlert
}

func (p *countingPusher) NotifyChanged(int64, int64, []store.Device) {}
func (p *countingPusher) NotifyNewEpisodes(userID int64, alerts []push.EpisodeAlert, devices []store.Device) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.alerts = append(p.alerts, alerts...)
}
func (p *countingPusher) NotifyEpisodeRecovery(int64, []push.EpisodeRef, []store.Device) {}

// A catalog that has not changed since it was last processed is skipped — no
// ledger lookups, no enclosure rewrite — and one that has changed alerts for
// exactly its new episode, as before.
func TestEpisodeCycleSkipsUnchangedCatalogs(t *testing.T) {
	_, st := pollTestWatcher(t)
	if err := st.RegisterDevice(1, "phone", "apns", "sandbox"); err != nil {
		t.Fatal(err)
	}
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	oldPodcasts, oldCatalog := fetchPodcasts, fetchCatalogIfChanged
	defer func() { fetchPodcasts, fetchCatalogIfChanged = oldPodcasts, oldCatalog }()
	fetchPodcasts = func(context.Context, string) (pc.PodcastList, error) {
		return pc.PodcastList{Podcasts: []pc.Podcast{{UUID: "p1", Title: "Show"}}}, nil
	}
	episodes := []pc.CatalogEpisode{{UUID: "e1", Title: "One", URL: "https://x/e1.mp3", Published: time.Now()}}
	version := "h1"
	var parsed int
	var sawPrev pc.CatalogValidators
	fetchCatalogIfChanged = func(ctx context.Context, uuid string, prev pc.CatalogValidators) (pc.CatalogPodcast, pc.CatalogValidators, bool, error) {
		sawPrev = prev
		next := pc.CatalogValidators{ETag: version, BodyHash: version}
		if prev.BodyHash == version {
			return pc.CatalogPodcast{}, next, false, nil
		}
		parsed++
		return pc.CatalogPodcast{Title: "Show", Episodes: episodes}, next, true, nil
	}
	pusher := &countingPusher{}
	cycle := func() {
		t.Helper()
		if err := cycleUser(context.Background(), st, pusher, logger, "all", 1); err != nil {
			t.Fatal(err)
		}
	}

	cycle() // first sight: seeds silently, remembers the catalog
	if parsed != 1 || len(pusher.alerts) != 0 {
		t.Fatalf("seed cycle: parsed=%d alerts=%v", parsed, pusher.alerts)
	}
	if url, _ := st.EnclosureURL(1, "e1"); url == "" {
		t.Fatal("enclosure index not built")
	}
	if _, err := st.FindEpisodesByEnclosure(1, "e1.mp3"); err != nil {
		t.Fatal(err)
	}

	cycle() // unchanged: skipped
	if parsed != 1 || sawPrev.BodyHash != "h1" || len(pusher.alerts) != 0 {
		t.Fatalf("unchanged cycle: parsed=%d prev=%+v alerts=%v", parsed, sawPrev, pusher.alerts)
	}

	version = "h2" // a new episode appears
	episodes = append(episodes, pc.CatalogEpisode{UUID: "e2", Title: "Two", URL: "https://x/e2.mp3", Published: time.Now()})
	cycle()
	if parsed != 2 || len(pusher.alerts) != 1 || pusher.alerts[0].EpisodeUUID != "e2" {
		t.Fatalf("changed cycle: parsed=%d alerts=%+v", parsed, pusher.alerts)
	}
	if url, _ := st.EnclosureURL(1, "e2"); url == "" {
		t.Error("new episode missing from the enclosure index")
	}
	cycle()
	if parsed != 2 || len(pusher.alerts) != 1 {
		t.Errorf("repeat cycle: parsed=%d alerts=%+v", parsed, pusher.alerts)
	}
}
