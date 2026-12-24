package api

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"testing"
	"time"

	"github.com/mdbraber/pocket-sessions-server/internal/pc"
	"github.com/mdbraber/pocket-sessions-server/internal/store"
	"github.com/mdbraber/pocket-sessions-server/internal/watch"
)

// The write to Pocket Casts happens outside the user lock — the watcher can
// classify the app's own upload while it is in the air — and the baseline is
// advanced afterwards against what it has become, not what it was.
func TestWriteThroughPushesOutsideUserLock(t *testing.T) {
	oldPush := pushProgress
	defer func() { pushProgress = oldPush }()

	s, st := relayTestServer(t)
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	watcher := watch.NewProgressWatcher(st, nil, logger, 30, "")
	s.progress = watcher
	if err := st.SetProgressCursor(1, 1000); err != nil {
		t.Fatal(err)
	}
	if err := st.SaveEpisodeProgress(1, []store.EpisodeProgress{
		{EpisodeUUID: "audio", PodcastUUID: "p1", PlayedUpTo: 100, PlayingStatus: pc.StatusInProgress, Duration: 900, Archived: 1},
		{EpisodeUUID: "video", PodcastUUID: "p2", PlayedUpTo: 100, PlayingStatus: pc.StatusInProgress},
		{EpisodeUUID: "done", PodcastUUID: "p3", PlayedUpTo: 900, PlayingStatus: pc.StatusCompleted},
	}); err != nil {
		t.Fatal(err)
	}
	episodes := []store.EpisodeEnclosure{
		{EpisodeUUID: "audio", PodcastUUID: "p1"}, {EpisodeUUID: "video", PodcastUUID: "p2"},
		{EpisodeUUID: "done", PodcastUUID: "p3"}, {EpisodeUUID: "broken", PodcastUUID: "p4"},
	}

	var pushed []string
	pushProgress = func(ctx context.Context, token, device string, ep pc.EpisodeProgress, cursor int64) (pc.ProgressSync, error) {
		pushed = append(pushed, ep.EpisodeUUID)
		if ep.EpisodeUUID == "broken" {
			return pc.ProgressSync{}, errors.New("pc said no")
		}
		if ep.EpisodeUUID == "video" {
			// Mid-write, the app uploads a later position for this episode.
			// It must not have to wait for this request to finish.
			observed := make(chan error, 1)
			go func() {
				observed <- watcher.ObserveAppRecords(1, []pc.EpisodeProgress{{
					EpisodeUUID: "video", PodcastUUID: "p2", PlayedUpTo: 700, HasPlayedUpTo: true,
					PlayingStatus: pc.StatusInProgress, Archived: -1, Starred: -1,
				}})
			}()
			select {
			case err := <-observed:
				if err != nil {
					t.Error(err)
				}
			case <-time.After(3 * time.Second):
				t.Error("user lock held across the write to Pocket Casts")
			}
		}
		return pc.ProgressSync{}, nil
	}

	link := store.PCLink{AccessToken: "pc-access"}
	result, writeErr, err := s.writeThrough(context.Background(), 1, &link, episodes, playbackReport{PositionSeconds: 500})
	if err != nil {
		t.Fatal(err)
	}
	if writeErr == nil {
		t.Error("the failed write was not reported")
	}
	want := []episodeOutcome{
		{Episode: "audio", Applied: true},
		{Episode: "video", Applied: true},
		{Episode: "done", Reason: "pc-completed"},
		{Episode: "broken", Reason: "write-failed"},
	}
	if len(result.Episodes) != len(want) {
		t.Fatalf("outcomes = %+v", result.Episodes)
	}
	for i, w := range want {
		if result.Episodes[i] != w {
			t.Errorf("outcome %d = %+v, want %+v", i, result.Episodes[i], w)
		}
	}
	if len(pushed) != 3 {
		t.Errorf("pushed = %v, want audio, video and broken (not the completed one)", pushed)
	}

	baseline, _ := st.AllEpisodeProgress(1)
	if got := baseline["audio"]; got.PlayedUpTo != 500 || got.Duration != 900 || got.Archived != 1 {
		t.Errorf("audio baseline = %+v, want position 500 keeping duration and archived", got)
	}
	// The app's upload (700) came in after the guard and is ahead of the
	// report (500): the baseline keeps it.
	if got := baseline["video"]; got.PlayedUpTo != 700 {
		t.Errorf("video baseline = %d, want the app's later 700", got.PlayedUpTo)
	}
	if got := baseline["done"]; got.PlayingStatus != pc.StatusCompleted || got.PlayedUpTo != 900 {
		t.Errorf("completed episode changed: %+v", got)
	}
	if _, known := baseline["broken"]; known {
		t.Error("baseline advanced for a write that failed")
	}

	// The watcher was told: a poll right after must not diff these episodes
	// against a fetch that began before the write finished — covered in
	// watch; here, the same report again is simply behind.
	pushed = nil
	result, _, _ = s.writeThrough(context.Background(), 1, &link, episodes[:1], playbackReport{PositionSeconds: 500})
	if len(pushed) != 0 || result.Episodes[0].Reason != "behind" {
		t.Errorf("repeat report: pushed=%v outcome=%+v", pushed, result.Episodes[0])
	}
}
