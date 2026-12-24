package store

import "strings"

// SeenEpisodes answers the two questions the episode watcher has about one
// podcast's catalog: which of these episode uuids it already knows, and
// whether the podcast has been seeded at all (a podcast with no rows is new
// to the watcher — its current episodes seed silently, no alerts). Asked per
// changed catalog, by key, instead of reading the whole ledger every cycle.
func (s *Store) SeenEpisodes(userID int64, podcastUUID string, episodeUUIDs []string) (seen map[string]bool, seeded bool, err error) {
	if err := s.rdb.QueryRow(`SELECT EXISTS(SELECT 1 FROM seen_episodes WHERE user_id = ? AND podcast_uuid = ?)`,
		userID, podcastUUID).Scan(&seeded); err != nil {
		return nil, false, err
	}
	seen = map[string]bool{}
	err = inChunks(episodeUUIDs, func(placeholders string, args []any) error {
		rows, err := s.rdb.Query(`SELECT episode_uuid FROM seen_episodes WHERE user_id = ? AND episode_uuid IN (`+placeholders+`)`,
			append([]any{userID}, args...)...)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var uuid string
			if err := rows.Scan(&uuid); err != nil {
				return err
			}
			seen[uuid] = true
		}
		return rows.Err()
	})
	return seen, seeded, err
}

// inChunks calls fn with an IN-list's placeholders and arguments, a few
// hundred values at a time (SQLite caps the number of bound parameters).
func inChunks(values []string, fn func(placeholders string, args []any) error) error {
	const chunk = 500
	for start := 0; start < len(values); start += chunk {
		part := values[start:min(start+chunk, len(values))]
		args := make([]any, len(part))
		for i, v := range part {
			args[i] = v
		}
		if err := fn(strings.TrimSuffix(strings.Repeat("?,", len(part)), ","), args); err != nil {
			return err
		}
	}
	return nil
}

// CatalogState is what the episode watcher remembers of the catalog it last
// processed for a podcast, so an unchanged one is neither downloaded (when
// the server honours the validators) nor parsed and diffed again.
type CatalogState struct {
	ETag         string
	LastModified string
	BodyHash     string
}

func (s *Store) CatalogStates(userID int64) (map[string]CatalogState, error) {
	rows, err := s.rdb.Query(`SELECT podcast_uuid, etag, last_modified, body_hash FROM catalog_state WHERE user_id = ?`, userID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]CatalogState{}
	for rows.Next() {
		var uuid string
		var st CatalogState
		if err := rows.Scan(&uuid, &st.ETag, &st.LastModified, &st.BodyHash); err != nil {
			return nil, err
		}
		out[uuid] = st
	}
	return out, rows.Err()
}

func (s *Store) SaveCatalogStates(userID int64, states map[string]CatalogState) error {
	if len(states) == 0 {
		return nil
	}
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	for uuid, st := range states {
		if _, err := tx.Exec(`
INSERT INTO catalog_state (user_id, podcast_uuid, etag, last_modified, body_hash, checked_at)
VALUES (?, ?, ?, ?, ?, datetime('now'))
ON CONFLICT(user_id, podcast_uuid) DO UPDATE SET
  etag = excluded.etag, last_modified = excluded.last_modified,
  body_hash = excluded.body_hash, checked_at = excluded.checked_at`,
			userID, uuid, st.ETag, st.LastModified, st.BodyHash); err != nil {
			return err
		}
	}
	return tx.Commit()
}

func (s *Store) MarkEpisodesSeen(userID int64, podcastUUID string, episodeUUIDs []string) error {
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	for _, uuid := range episodeUUIDs {
		if _, err := tx.Exec(`INSERT OR IGNORE INTO seen_episodes(user_id, episode_uuid, podcast_uuid) VALUES (?, ?, ?)`,
			userID, uuid, podcastUUID); err != nil {
			return err
		}
	}
	return tx.Commit()
}

// SetNotifyPodcasts replaces one device's reported notification toggles — the
// payload is that device's authoritative full set.
func (s *Store) SetNotifyPodcasts(userID int64, deviceID string, podcastUUIDs []string) error {
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err := tx.Exec(`DELETE FROM notify_podcasts WHERE user_id = ? AND device_id = ?`, userID, deviceID); err != nil {
		return err
	}
	for _, uuid := range podcastUUIDs {
		if _, err := tx.Exec(`INSERT OR IGNORE INTO notify_podcasts(user_id, device_id, podcast_uuid) VALUES (?, ?, ?)`,
			userID, deviceID, uuid); err != nil {
			return err
		}
	}
	return tx.Commit()
}

// NotifyPodcastUUIDs is the union of every device's toggles — if any device
// wants alerts for a podcast, the user gets them (on all devices; APNs has no
// per-device opt-out worth modeling here).
func (s *Store) NotifyPodcastUUIDs(userID int64) (map[string]bool, error) {
	rows, err := s.rdb.Query(`SELECT DISTINCT podcast_uuid FROM notify_podcasts WHERE user_id = ?`, userID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]bool{}
	for rows.Next() {
		var uuid string
		if err := rows.Scan(&uuid); err != nil {
			return nil, err
		}
		out[uuid] = true
	}
	return out, rows.Err()
}

// SetNotifyEnabled records a device's "New Episodes" switch. The app's own
// toggle used to be purely local, so turning it off changed nothing here and the
// watcher kept alerting on every podcast the account had ever enabled.
func (s *Store) SetNotifyEnabled(userID int64, deviceID string, enabled bool) error {
	_, err := s.db.Exec(`INSERT INTO notify_settings(user_id, device_id, enabled) VALUES (?, ?, ?)
		ON CONFLICT(user_id, device_id) DO UPDATE SET enabled = excluded.enabled`,
		userID, deviceID, enabled)
	return err
}

// NotifyEnabledDevices filters a device list down to those that still want visible
// new-episode alerts.
//
// The switch is PER DEVICE: turning New Episodes off on your phone silences the phone
// and says nothing about your iPad. A device that has never reported (an older build)
// has no row and keeps its previous behaviour — alerts on.
func (s *Store) NotifyEnabledDevices(userID int64, devices []Device) ([]Device, error) {
	rows, err := s.rdb.Query(`SELECT device_id FROM notify_settings WHERE user_id = ? AND enabled = 0`, userID)
	if err != nil {
		return devices, err // fail open: a store hiccup must not silently stop alerts
	}
	defer rows.Close()
	disabled := map[string]bool{}
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			return devices, err
		}
		disabled[id] = true
	}
	if err := rows.Err(); err != nil {
		return devices, err
	}
	out := make([]Device, 0, len(devices))
	for _, d := range devices {
		if !disabled[d.DeviceID] {
			out = append(out, d)
		}
	}
	return out, nil
}

// LinkedUserIDs lists users with a PC link — the set the episode watcher serves.
func (s *Store) LinkedUserIDs() ([]int64, error) {
	rows, err := s.rdb.Query(`SELECT user_id FROM pc_links`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []int64
	for rows.Next() {
		var id int64
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		out = append(out, id)
	}
	return out, rows.Err()
}
