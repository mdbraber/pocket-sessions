package api

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/mdbraber/pocket-sessions-server/internal/pc"
	"github.com/mdbraber/pocket-sessions-server/internal/store"
)

// POST /api/v1/playback — an external player (OwnTube, or any service the
// account also watches through) reports playback state, and PCS writes it
// through to Pocket Casts as a sync record. The episode is identified by an
// enclosure-URL fragment (for OwnTube feeds: the videoId), resolved against
// an index of the subscribed podcasts' public catalogs.
//
// The echo guard keeps the PC→PCS→hook→OwnTube→here loop from oscillating:
// state that is not ahead of what PCS already knows from its watcher baseline
// is dropped, and the baseline is advanced on every accepted write so the
// watcher's next poll sees its own change as no-op (no hooks re-fired).
type playbackReport struct {
	EnclosureContains string `json:"enclosureContains"`
	PositionSeconds   int64  `json:"positionSeconds"`
	DurationSeconds   int64  `json:"durationSeconds,omitempty"`
	Completed         bool   `json:"completed"`
}

type playbackResult struct {
	Applied bool   `json:"applied"`
	Reason  string `json:"reason,omitempty"`
	Episode string `json:"episodeUuid,omitempty"`
	// Every episode the report resolved to (audio/video variants, the same
	// video in several feeds), each with its own outcome.
	Episodes []episodeOutcome `json:"episodes,omitempty"`
}

type episodeOutcome struct {
	Episode string `json:"episodeUuid"`
	Applied bool   `json:"applied"`
	Reason  string `json:"reason,omitempty"`
}

// Positions beyond this are rejected outright: one bogus value would
// otherwise make every real report "behind" until the episode completes.
const maxReportSeconds = 30 * 24 * 60 * 60

// applyPlayback decides whether an external report is ahead of the known
// Pocket Casts state, and whether it completes the episode. Pure so the
// loop-prevention rules are testable.
func applyPlayback(prev store.EpisodeProgress, known bool, report playbackReport) (apply bool, reason string, completed bool) {
	completed = report.Completed
	// OwnTube's "watched" flag is sticky: once a video is watched, every later
	// report says completed. If PC has since reopened the episode (mark
	// unplayed, or listening again), that flag is an echo of the old state —
	// honour it only when the report really is at the end.
	if completed && known && prev.Reopened == 1 &&
		!nearEnd(report.PositionSeconds, firstPositive(report.DurationSeconds, prev.Duration)) {
		completed = false
	}
	if completed {
		if known && prev.PlayingStatus == pc.StatusCompleted {
			return false, "already-completed", true
		}
		return true, "", true
	}
	// Completion is sticky on both sides: a position-only report never
	// un-finishes an episode PC already considers done.
	if known && prev.PlayingStatus == pc.StatusCompleted {
		return false, "pc-completed", false
	}
	if known && report.PositionSeconds <= prev.PlayedUpTo {
		return false, "behind", false
	}
	return true, "", false
}

// nearEnd: within the last 5% (at least 30s) of a known duration.
func nearEnd(position, duration int64) bool {
	if duration <= 0 {
		return false
	}
	margin := max(duration/20, 30)
	return position >= duration-margin
}

func firstPositive(values ...int64) int64 {
	for _, v := range values {
		if v > 0 {
			return v
		}
	}
	return 0
}

func (s *Server) handlePlaybackReport(w http.ResponseWriter, r *http.Request, userID int64) {
	var in playbackReport
	if err := json.NewDecoder(r.Body).Decode(&in); err != nil {
		http.Error(w, "bad request", http.StatusBadRequest)
		return
	}
	in.EnclosureContains = strings.TrimSpace(in.EnclosureContains)
	// A too-short fragment would substring-match unrelated enclosures.
	if len(in.EnclosureContains) < 6 || in.PositionSeconds < 0 || in.DurationSeconds < 0 ||
		in.PositionSeconds > maxReportSeconds || in.DurationSeconds > maxReportSeconds {
		http.Error(w, "bad request: need {enclosureContains (>=6 chars), positionSeconds}", http.StatusBadRequest)
		return
	}
	if in.DurationSeconds > 0 && in.PositionSeconds > in.DurationSeconds {
		in.PositionSeconds = in.DurationSeconds
	}

	link, linked, err := s.store.PCLink(userID)
	if err != nil {
		http.Error(w, "store failed", http.StatusInternalServerError)
		return
	}
	if !linked {
		http.Error(w, errNotLinked.Error(), http.StatusPreconditionRequired)
		return
	}

	// The work below must not die with the request: a reporter that gives up
	// (n8n's 30s timeout) would otherwise cut an index rebuild short, save a
	// partial index and poison the miss cache for its retry.
	ctx, cancel := context.WithTimeout(context.WithoutCancel(r.Context()), 3*time.Minute)
	defer cancel()

	// A remembered miss answers instantly — re-reported non-feed videos must
	// not trigger a catalog sweep every cycle.
	if s.encMiss.hit(userID, in.EnclosureContains) {
		writeJSON(w, playbackResult{Applied: false, Reason: "unknown-episode"})
		return
	}
	episodes, err := s.store.FindEpisodesByEnclosure(userID, in.EnclosureContains)
	if err != nil {
		http.Error(w, "store failed", http.StatusInternalServerError)
		return
	}
	if len(episodes) == 0 && s.encRefreshLim.allow(userID) {
		// The episode watcher keeps the index fresh; a miss here is a feed
		// episode newer than its last cycle. Rebuild (at most once per
		// cooldown) and retry once. Only a completed rebuild may cache a miss
		// — and it resets the user's old misses, which may be hits now.
		rebuildErr := s.refreshEnclosureIndex(ctx, userID, &link)
		if rebuildErr != nil {
			s.logger.Warn("playback report: enclosure index", "err", rebuildErr)
		} else {
			s.encMiss.clear(userID)
		}
		episodes, err = s.store.FindEpisodesByEnclosure(userID, in.EnclosureContains)
		if err != nil {
			http.Error(w, "store failed", http.StatusInternalServerError)
			return
		}
		if len(episodes) == 0 && rebuildErr == nil {
			s.encMiss.add(userID, in.EnclosureContains)
		}
	}
	if len(episodes) == 0 {
		writeJSON(w, playbackResult{Applied: false, Reason: "unknown-episode"})
		return
	}

	result, writeErr, err := s.writeThrough(ctx, userID, &link, episodes, in)
	if err != nil {
		http.Error(w, "store failed", http.StatusInternalServerError)
		return
	}

	for _, outcome := range result.Episodes {
		if outcome.Applied && !result.Applied {
			result.Applied = true
			result.Episode = outcome.Episode
		}
	}
	if !result.Applied {
		if writeErr != nil {
			http.Error(w, "pocket casts write failed: "+writeErr.Error(), http.StatusBadGateway)
			return
		}
		result.Episode = result.Episodes[0].Episode
		result.Reason = result.Episodes[0].Reason
		writeJSON(w, result)
		return
	}

	// Tell the user's devices something changed upstream so the app re-syncs.
	// As in the queue write: the nudge has to advance, because a device
	// refreshes its Pocket Casts data on a push only when it does.
	originDevice := r.Header.Get("X-Device-Id")
	if err := s.store.BumpNudge(userID, originDevice); err != nil {
		s.logger.Warn("nudge bump after playback write", "err", err)
	}
	s.changes.wake(userID)
	if cursor, cErr := s.store.Cursor(userID); cErr == nil {
		s.fanOut(userID, cursor, originDevice)
	}
	writeJSON(w, result)
}

// writeThrough applies one report to every episode it resolved to, in three
// steps: the echo guard against the baseline (under the user lock), the sync
// record writes to PC (outside it — each can take as long as PC likes, and
// the relay's observer and the watcher's commits must not queue behind
// them), and the baseline advance (under the lock again, re-checked against
// what the baseline has become meanwhile). The episodes are announced to the
// watcher for the duration, so no poll diffs them against a half-done write.
func (s *Server) writeThrough(ctx context.Context, userID int64, link *store.PCLink,
	episodes []store.EpisodeEnclosure, in playbackReport) (result playbackResult, writeErr, err error) {

	locked := func(fn func() error) error {
		if s.progress == nil {
			return fn()
		}
		return s.progress.WithUserLock(userID, fn)
	}
	uuids := make([]string, 0, len(episodes))
	for _, episode := range episodes {
		uuids = append(uuids, episode.EpisodeUUID)
	}
	if s.progress != nil {
		defer s.progress.BeginExternalWrite(userID, uuids)()
	}

	// 1. Decide, against the baseline.
	type write struct {
		index int // into result.Episodes
		next  pc.EpisodeProgress
	}
	var writes []write
	err = locked(func() error {
		baseline, err := s.store.EpisodeProgressFor(userID, uuids)
		if err != nil {
			return err
		}
		for i, episode := range episodes {
			prev, known := s.knownState(userID, baseline, episode.EpisodeUUID)
			ok, reason, completed := applyPlayback(prev, known, in)
			result.Episodes = append(result.Episodes, episodeOutcome{Episode: episode.EpisodeUUID, Reason: reason})
			if !ok {
				continue
			}
			status := int64(pc.StatusInProgress)
			if completed {
				status = pc.StatusCompleted
			}
			writes = append(writes, write{index: i, next: pc.EpisodeProgress{
				EpisodeUUID:   episode.EpisodeUUID,
				PodcastUUID:   episode.PodcastUUID,
				PlayedUpTo:    in.PositionSeconds,
				PlayingStatus: status,
				Duration:      firstPositive(in.DurationSeconds, prev.Duration),
			}})
		}
		return nil
	})
	if err != nil || len(writes) == 0 {
		return result, nil, err
	}

	// 2. Write to PC, outside the lock.
	cursor, _ := s.store.ProgressCursor(userID)
	var written []write
	for _, wr := range writes {
		_, err := pushProgress(ctx, link.AccessToken, "pcs-server", wr.next, cursor)
		if err != nil && link.RefreshToken != "" && s.renewLink(ctx, userID, link, locked) {
			_, err = pushProgress(ctx, link.AccessToken, "pcs-server", wr.next, cursor)
		}
		if err != nil {
			s.logger.Error("playback write-through", "episode", wr.next.EpisodeUUID, "err", err)
			writeErr = err
			result.Episodes[wr.index].Reason = "write-failed"
			continue
		}
		result.Episodes[wr.index].Applied = true
		written = append(written, wr)
		s.logger.Info("playback write-through",
			"user", userID, "episode", wr.next.EpisodeUUID,
			"playedUpTo", wr.next.PlayedUpTo, "status", wr.next.PlayingStatus)
	}
	if len(written) == 0 {
		return result, writeErr, nil
	}

	// 3. Advance the baseline to what we just wrote so the watcher's next poll
	// treats PC's echo of this change as already-known — no hooks fire, and
	// the report can't bounce back to its origin. The guard runs again on the
	// baseline as it is now: if the app's own upload moved the episode past
	// this report while the write was in the air, the baseline keeps that.
	saveErr := locked(func() error {
		writtenUUIDs := make([]string, 0, len(written))
		for _, wr := range written {
			writtenUUIDs = append(writtenUUIDs, wr.next.EpisodeUUID)
		}
		baseline, err := s.store.EpisodeProgressFor(userID, writtenUUIDs)
		if err != nil {
			return err
		}
		var save []store.EpisodeProgress
		for _, wr := range written {
			current, known := s.knownState(userID, baseline, wr.next.EpisodeUUID)
			ok, _, completed := applyPlayback(current, known, in)
			if !ok {
				continue
			}
			saved := store.EpisodeProgress{
				EpisodeUUID:   wr.next.EpisodeUUID,
				PodcastUUID:   wr.next.PodcastUUID,
				PlayedUpTo:    wr.next.PlayedUpTo,
				PlayingStatus: wr.next.PlayingStatus,
				Duration:      wr.next.Duration,
				// Not part of the report; keep the flags the watcher knows about.
				Archived: current.Archived,
				Reopened: current.Reopened,
			}
			if completed {
				saved.Reopened = 0
			}
			save = append(save, saved)
		}
		if len(save) == 0 {
			return nil
		}
		return s.store.SaveEpisodeProgress(userID, save)
	})
	if saveErr != nil {
		s.logger.Warn("playback report: baseline save", "err", saveErr)
	}
	return result, writeErr, nil
}

// knownState is what PCS knows of an episode: its baseline row, or — the
// watcher baseline only knows episodes PC returned to its polls (its seed
// excludes archived ones) — the replica's, whose deep sweep covers the rest.
// Without the fallback an old finished episode would read as "unknown" and a
// stray position report would un-complete it.
func (s *Server) knownState(userID int64, baseline map[string]store.EpisodeProgress, episodeUUID string) (store.EpisodeProgress, bool) {
	if prev, known := baseline[episodeUUID]; known {
		return prev, true
	}
	if st, found, err := s.store.LoadReplicaEpisode(userID, episodeUUID); err == nil && found {
		return store.EpisodeProgress{
			EpisodeUUID: st.EpisodeUUID, PodcastUUID: st.PodcastUUID,
			PlayedUpTo: st.PlayedUpTo, PlayingStatus: st.PlayingStatus,
			Duration: st.Duration, Archived: st.Archived,
		}, true
	}
	return store.EpisodeProgress{}, false
}

// renewLink exchanges the refresh token for a new access token. Under the
// user lock, so a concurrent poll can't spend the same (rotating) refresh
// token; if one already renewed it, that token is used instead.
func (s *Server) renewLink(ctx context.Context, userID int64, link *store.PCLink, locked func(func() error) error) bool {
	renewed := false
	_ = locked(func() error {
		if current, ok, err := s.store.PCLink(userID); err == nil && ok {
			if current.AccessToken != link.AccessToken {
				*link, renewed = current, true
				return nil
			}
			*link = current
		}
		if link.RefreshToken == "" {
			return nil
		}
		exchange, err := pc.ExchangeRefreshToken(ctx, link.RefreshToken, link.Scope)
		if err != nil {
			return nil
		}
		link.AccessToken = exchange.AccessToken
		if exchange.RefreshToken != "" {
			link.RefreshToken = exchange.RefreshToken
		}
		_ = s.store.SetPCLink(userID, *link)
		renewed = true
		return nil
	})
	return renewed
}

// refreshEnclosureIndex rebuilds the enclosure-URL index from the subscribed
// podcasts' public catalogs, a few catalogs at a time. It runs on a lookup
// miss, which is rare (new feed, new episode), and fetches every catalog in
// full — a miss means the index is behind, so nothing is skipped as unchanged.
func (s *Server) refreshEnclosureIndex(ctx context.Context, userID int64, link *store.PCLink) error {
	list, err := fetchPodcasts(ctx, link.AccessToken)
	if err != nil && link.RefreshToken != "" {
		if exchange, exErr := pc.ExchangeRefreshToken(ctx, link.RefreshToken, link.Scope); exErr == nil {
			link.AccessToken = exchange.AccessToken
			if exchange.RefreshToken != "" {
				link.RefreshToken = exchange.RefreshToken
			}
			_ = s.store.SetPCLink(userID, *link)
			list, err = fetchPodcasts(ctx, link.AccessToken)
		}
	}
	if err != nil {
		return err
	}
	entries := map[string][]store.EpisodeEnclosure{}
	var failed int
	var mu sync.Mutex
	var wg sync.WaitGroup
	sem := make(chan struct{}, 6)
	for _, podcast := range list.Podcasts {
		wg.Go(func() {
			sem <- struct{}{}
			defer func() { <-sem }()
			catalog, err := fetchCatalog(ctx, podcast.UUID)
			mu.Lock()
			defer mu.Unlock()
			if err != nil {
				s.logger.Debug("enclosure index: catalog", "podcast", podcast.UUID, "err", err)
				failed++
				return
			}
			for _, ep := range catalog.Episodes {
				entries[podcast.UUID] = append(entries[podcast.UUID], store.EpisodeEnclosure{
					EpisodeUUID: ep.UUID,
					PodcastUUID: podcast.UUID,
					URL:         ep.URL,
				})
			}
		})
	}
	wg.Wait()
	if err := s.store.SaveEpisodeEnclosures(userID, entries); err != nil {
		return err
	}
	// A rebuild that missed podcasts must not be trusted to cache misses.
	if failed > 0 {
		return fmt.Errorf("enclosure index: %d of %d catalogs failed", failed, len(list.Podcasts))
	}
	return nil
}

// Overridable for tests.
var pushProgress = pc.PushProgress
