package store

import "database/sql"

// An index of enclosure URLs across the account's subscribed podcasts, built
// lazily from Pocket Casts' public catalogs. External playback reports (POST
// /api/v1/playback) identify an episode by an enclosure substring — for
// OwnTube that's the videoId — and this is what resolves it.

type EpisodeEnclosure struct {
	EpisodeUUID string
	PodcastUUID string
	URL         string
}

// SaveEpisodeEnclosures replaces the index rows of every podcast in
// byPodcast with the given entries, so episodes a feed has dropped (or
// republished under a new uuid) stop resolving. Podcasts absent from the map
// — a catalog fetch that failed this round — keep their rows. A podcast whose
// rows already match is left alone: most catalogs don't change between
// cycles, and rewriting them all was the bulk of every cycle's writes.
func (s *Store) SaveEpisodeEnclosures(userID int64, byPodcast map[string][]EpisodeEnclosure) error {
	if len(byPodcast) == 0 {
		return nil
	}
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	var stmt *sql.Stmt
	for podcastUUID, entries := range byPodcast {
		// Last entry wins for a repeated uuid, as the upsert below would have it.
		want := make(map[string]string, len(entries))
		for _, e := range entries {
			if e.EpisodeUUID == "" || e.URL == "" {
				continue
			}
			want[e.EpisodeUUID] = e.URL
		}
		same, err := enclosuresMatch(tx, userID, podcastUUID, want)
		if err != nil {
			return err
		}
		if same {
			continue
		}
		if stmt == nil {
			stmt, err = tx.Prepare(`
INSERT INTO episode_enclosures (user_id, episode_uuid, podcast_uuid, url, updated_at)
VALUES (?, ?, ?, ?, datetime('now'))
ON CONFLICT (user_id, episode_uuid) DO UPDATE SET
  podcast_uuid = excluded.podcast_uuid, url = excluded.url, updated_at = excluded.updated_at`)
			if err != nil {
				return err
			}
			defer stmt.Close()
		}
		if _, err := tx.Exec(`DELETE FROM episode_enclosures WHERE user_id = ? AND podcast_uuid = ?`, userID, podcastUUID); err != nil {
			return err
		}
		for episodeUUID, url := range want {
			if _, err := stmt.Exec(userID, episodeUUID, podcastUUID, url); err != nil {
				return err
			}
		}
	}
	return tx.Commit()
}

// enclosuresMatch reports whether a podcast's stored rows are exactly want.
func enclosuresMatch(tx *sql.Tx, userID int64, podcastUUID string, want map[string]string) (bool, error) {
	rows, err := tx.Query(`SELECT episode_uuid, url FROM episode_enclosures WHERE user_id = ? AND podcast_uuid = ?`, userID, podcastUUID)
	if err != nil {
		return false, err
	}
	defer rows.Close()
	n, same := 0, true
	for rows.Next() {
		var uuid, url string
		if err := rows.Scan(&uuid, &url); err != nil {
			return false, err
		}
		n++
		if got, ok := want[uuid]; !ok || got != url {
			same = false
		}
	}
	return same && n == len(want), rows.Err()
}

// FindEpisodesByEnclosure returns every episode whose enclosure URL contains
// the given fragment. For OwnTube the fragment is a videoId, and one video is
// published as several episodes (the audio and video variants, and the same
// video in more than one feed) — a report applies to all of them.
func (s *Store) FindEpisodesByEnclosure(userID int64, fragment string) ([]EpisodeEnclosure, error) {
	rows, err := s.rdb.Query(`
SELECT episode_uuid, podcast_uuid, url FROM episode_enclosures
WHERE user_id = ? AND instr(url, ?) > 0
ORDER BY episode_uuid`, userID, fragment)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []EpisodeEnclosure
	for rows.Next() {
		var e EpisodeEnclosure
		if err := rows.Scan(&e.EpisodeUUID, &e.PodcastUUID, &e.URL); err != nil {
			return nil, err
		}
		out = append(out, e)
	}
	return out, rows.Err()
}

// EnclosureEpisodes returns the enclosure index as a uuid → URL map — the
// set of first-party feed episodes (used to exempt them from bulk-burst hook
// suppression and to drive replay).
func (s *Store) EnclosureEpisodes(userID int64, match string) (map[string]string, error) {
	rows, err := s.rdb.Query(`
SELECT episode_uuid, url FROM episode_enclosures
WHERE user_id = ? AND (? = '' OR instr(url, ?) > 0)`, userID, match, match)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]string{}
	for rows.Next() {
		var uuid, url string
		if err := rows.Scan(&uuid, &url); err != nil {
			return nil, err
		}
		out[uuid] = url
	}
	return out, rows.Err()
}

// ReplicaEpisodeState is the replica's current view of one episode.
type ReplicaEpisodeState struct {
	EpisodeUUID   string
	PodcastUUID   string
	PlayedUpTo    int64
	PlayingStatus int64
	Duration      int64
	Archived      int64
}

// ReplicaIndexedEpisodes returns replica state for every episode that appears
// in the enclosure index — the feed episodes a replay would re-deliver.
func (s *Store) ReplicaIndexedEpisodes(userID int64, match string) ([]ReplicaEpisodeState, error) {
	rows, err := s.rdb.Query(`
SELECT r.uuid, r.podcast_uuid, r.played_up_to, r.playing_status, r.duration, r.archived
FROM pc_replica r
JOIN episode_enclosures e ON e.user_id = r.user_id AND e.episode_uuid = r.uuid
WHERE r.user_id = ? AND r.kind = 'episode' AND (? = '' OR instr(e.url, ?) > 0)`, userID, match, match)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []ReplicaEpisodeState
	for rows.Next() {
		var st ReplicaEpisodeState
		if err := rows.Scan(&st.EpisodeUUID, &st.PodcastUUID, &st.PlayedUpTo, &st.PlayingStatus, &st.Duration, &st.Archived); err != nil {
			return nil, err
		}
		out = append(out, st)
	}
	return out, rows.Err()
}

// LoadReplicaEpisode returns the replica's state for one episode — the fallback
// for episodes the watcher baseline has never seen (its seed excludes
// archived episodes; the replica's deep sweep doesn't).
func (s *Store) LoadReplicaEpisode(userID int64, uuid string) (ReplicaEpisodeState, bool, error) {
	var st ReplicaEpisodeState
	err := s.rdb.QueryRow(`
SELECT uuid, podcast_uuid, played_up_to, playing_status, duration, archived
FROM pc_replica WHERE user_id = ? AND kind = 'episode' AND uuid = ?`, userID, uuid).
		Scan(&st.EpisodeUUID, &st.PodcastUUID, &st.PlayedUpTo, &st.PlayingStatus, &st.Duration, &st.Archived)
	if err == sql.ErrNoRows {
		return ReplicaEpisodeState{}, false, nil
	}
	if err != nil {
		return ReplicaEpisodeState{}, false, err
	}
	return st, true, nil
}

// EnclosureURL returns one episode's indexed enclosure URL ("" if unknown).
func (s *Store) EnclosureURL(userID int64, episodeUUID string) (string, error) {
	var url string
	err := s.rdb.QueryRow(`SELECT url FROM episode_enclosures WHERE user_id = ? AND episode_uuid = ?`,
		userID, episodeUUID).Scan(&url)
	if err == sql.ErrNoRows {
		return "", nil
	}
	return url, err
}
