// Package watch is the new-episode watcher: PC's own episode pushes can never
// reach this fork (APNs delivery is keyed to the bundle id, and PC only signs
// for theirs), so the server polls the public catalog for every subscription,
// diffs against the seen_episodes ledger, and pushes — a silent wake so devices
// refresh, plus visible alerts for podcasts whose synced notification toggle
// is on.
package watch

import (
	"context"
	"log/slog"
	"sync"
	"time"

	"github.com/mdbraber/pocket-sessions-server/internal/pc"
	"github.com/mdbraber/pocket-sessions-server/internal/push"
	"github.com/mdbraber/pocket-sessions-server/internal/store"
)

const (
	concurrency          = 6
	maxAlertsPerFeed     = 3                  // a feed glitch must not become a notification storm
	alertFreshnessWindow = 7 * 24 * time.Hour // never alert for back-catalog episodes
)

// Overridable for tests.
var (
	fetchPodcasts         = pc.FetchPodcasts
	fetchCatalogIfChanged = pc.FetchCatalogIfChanged
)

// Run polls until ctx ends. notifyMode: "synced" (per-podcast toggle), "all",
// or "off" (silent wakes only).
func Run(ctx context.Context, st *store.Store, pusher push.Pusher, logger *slog.Logger, interval time.Duration, notifyMode string) {
	logger.Info("episode watcher running", "interval", interval, "notify", notifyMode)
	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	for {
		cycle(ctx, st, pusher, logger, notifyMode)
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

func cycle(ctx context.Context, st *store.Store, pusher push.Pusher, logger *slog.Logger, notifyMode string) {
	userIDs, err := st.LinkedUserIDs()
	if err != nil {
		logger.Warn("watcher: linked users", "err", err)
		return
	}
	for _, userID := range userIDs {
		if err := cycleUser(ctx, st, pusher, logger, notifyMode, userID); err != nil {
			logger.Warn("watcher cycle", "user", userID, "err", err)
		}
	}
}

func cycleUser(ctx context.Context, st *store.Store, pusher push.Pusher, logger *slog.Logger, notifyMode string, userID int64) error {
	link, linked, err := st.PCLink(userID)
	if err != nil || !linked {
		return err
	}

	list, err := fetchPodcasts(ctx, link.AccessToken)
	if err != nil && link.RefreshToken != "" {
		// Access token expired — renew on the lineage's own scope and retry once.
		exchange, exErr := pc.ExchangeRefreshToken(ctx, link.RefreshToken, link.Scope)
		if exErr != nil {
			return err
		}
		link.AccessToken = exchange.AccessToken
		if exchange.RefreshToken != "" {
			link.RefreshToken = exchange.RefreshToken
		}
		_ = st.SetPCLink(userID, link)
		list, err = fetchPodcasts(ctx, link.AccessToken)
	}
	if err != nil {
		return err
	}

	// What each podcast's catalog looked like when it was last processed in
	// full: an unchanged one is skipped — no parse, no ledger lookups, no
	// enclosure rewrite.
	catalogStates, err := st.CatalogStates(userID)
	if err != nil {
		return err
	}
	// "synced" alerts on either signal: PC's synced per-podcast setting (empty
	// on accounts that never ran settings-sync) or the toggles the app reports
	// through /session/v1/notify-podcasts.
	appToggles, err := st.NotifyPodcastUUIDs(userID)
	if err != nil {
		return err
	}

	type feedResult struct {
		podcast pc.Podcast
		fresh   []pc.CatalogEpisode // unseen, newest feed entries
		seeded  bool                // first sight of this podcast: seed silently
		title   string
		state   store.CatalogState // remembered once this catalog is fully processed
		entries []store.EpisodeEnclosure
	}
	sem := make(chan struct{}, concurrency)
	var wg sync.WaitGroup
	var mu sync.Mutex
	var results []feedResult
	newStates := map[string]store.CatalogState{}
	for _, podcast := range list.Podcasts {
		wg.Add(1)
		go func(podcast pc.Podcast) {
			defer wg.Done()
			sem <- struct{}{}
			defer func() { <-sem }()
			known := catalogStates[podcast.UUID]
			catalog, validators, changed, err := fetchCatalogIfChanged(ctx, podcast.UUID,
				pc.CatalogValidators{ETag: known.ETag, LastModified: known.LastModified, BodyHash: known.BodyHash})
			if err != nil {
				logger.Warn("watcher: catalog", "uuid", podcast.UUID, "err", err)
				return
			}
			state := store.CatalogState{ETag: validators.ETag, LastModified: validators.LastModified, BodyHash: validators.BodyHash}
			if !changed {
				if state != known { // same document under fresh validators
					mu.Lock()
					newStates[podcast.UUID] = state
					mu.Unlock()
				}
				return
			}
			res := feedResult{podcast: podcast, title: catalog.Title, state: state}
			uuids := make([]string, 0, len(catalog.Episodes))
			res.entries = make([]store.EpisodeEnclosure, 0, len(catalog.Episodes))
			for _, ep := range catalog.Episodes {
				uuids = append(uuids, ep.UUID)
				res.entries = append(res.entries, store.EpisodeEnclosure{EpisodeUUID: ep.UUID, PodcastUUID: podcast.UUID, URL: ep.URL})
			}
			seenEpisodes, seeded, err := st.SeenEpisodes(userID, podcast.UUID, uuids)
			if err != nil {
				logger.Warn("watcher: seen ledger", "uuid", podcast.UUID, "err", err)
				return
			}
			res.seeded = !seeded
			for _, ep := range catalog.Episodes {
				if !seenEpisodes[ep.UUID] {
					res.fresh = append(res.fresh, ep)
				}
			}
			mu.Lock()
			results = append(results, res)
			mu.Unlock()
		}(podcast)
	}
	wg.Wait()
	// The catalogs fetched here also refresh the enclosure index — the map
	// from media URL to episode that playback reports, the bulk-burst
	// exemption and replay all depend on. Building it only on a lookup miss
	// left new feed episodes out of it until something happened to miss.
	enclosures := map[string][]store.EpisodeEnclosure{}
	for _, res := range results {
		enclosures[res.podcast.UUID] = res.entries
	}
	enclosuresSaved := true
	if err := st.SaveEpisodeEnclosures(userID, enclosures); err != nil {
		logger.Warn("watcher: enclosure index", "err", err)
		enclosuresSaved = false
	}

	var alerts []push.EpisodeAlert
	// Every fresh episode, alert-worthy or not: recovery repairs the app's DATA, so it is not
	// gated on notification settings the way `alerts` is.
	var recovery []push.EpisodeRef
	newCount := 0
	for _, res := range results {
		uuids := make([]string, 0, len(res.fresh))
		for _, ep := range res.fresh {
			uuids = append(uuids, ep.UUID)
		}
		if len(uuids) > 0 {
			if err := st.MarkEpisodesSeen(userID, res.podcast.UUID, uuids); err != nil {
				logger.Warn("watcher: mark seen", "err", err)
				continue // do NOT alert what we couldn't record — it would repeat forever
			}
		}
		// Only now is this catalog done with: remembering it any earlier
		// would skip it next cycle with its episodes unrecorded or unindexed.
		if enclosuresSaved {
			newStates[res.podcast.UUID] = res.state
		}
		if res.seeded {
			continue // first sight of this podcast: current episodes are old news
		}
		newCount += len(res.fresh)
		for _, ep := range res.fresh {
			// Same freshness bound as the alerts: a back-catalog episode surfacing is not a
			// delivery the app can have missed, so there is nothing to recover.
			if time.Since(ep.Published) > alertFreshnessWindow {
				continue
			}
			recovery = append(recovery, push.EpisodeRef{PodcastUUID: res.podcast.UUID, EpisodeUUID: ep.UUID})
		}

		notify := notifyMode == "all" || (notifyMode == "synced" && (res.podcast.NotifyEnabled || appToggles[res.podcast.UUID]))
		if !notify {
			continue
		}
		count := 0
		for _, ep := range res.fresh {
			if time.Since(ep.Published) > alertFreshnessWindow || count >= maxAlertsPerFeed {
				continue
			}
			title := res.podcast.Title
			if title == "" {
				title = res.title
			}
			alerts = append(alerts, push.EpisodeAlert{
				PodcastUUID:  res.podcast.UUID,
				PodcastTitle: title,
				EpisodeUUID:  ep.UUID,
				EpisodeTitle: ep.Title,
			})
			count++
		}
	}

	if err := st.SaveCatalogStates(userID, newStates); err != nil {
		logger.Warn("watcher: catalog state", "err", err)
	}

	if newCount == 0 && len(alerts) == 0 {
		return nil
	}
	devices, err := st.DevicesExcept(userID, "") // no originator — everyone gets woken
	if err != nil {
		return err
	}
	logger.Info("watcher: new episodes", "user", userID, "episodes", newCount, "alerts", len(alerts))
	// Silent wake first: EVERY device refreshes so the Inbox fills, whatever each one has
	// chosen about visible alerts. The cursor value is unused by the handler.
	pusher.NotifyChanged(userID, 0, devices)
	// Then the silent recovery signal, to EVERY device: it carries the uuids the visible alert
	// carries but cannot deliver in the background, and it repairs data rather than notifying,
	// so the per-device "New Episodes" switch does not apply to it.
	pusher.NotifyEpisodeRecovery(userID, recovery, devices)
	if len(alerts) > 0 {
		// The "New Episodes" switch is per device — turning it off on one silences that one
		// and says nothing about the others, so the ALERT fan-out is filtered while the
		// silent wake above is not.
		alertDevices, err := st.NotifyEnabledDevices(userID, devices)
		if err != nil {
			logger.Warn("watcher: notify settings", "err", err)
			alertDevices = devices
		}
		if len(alertDevices) > 0 {
			pusher.NotifyNewEpisodes(userID, alerts, alertDevices)
		}
	}
	return nil
}
