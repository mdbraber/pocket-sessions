package store

import (
	"bytes"
	"encoding/json"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/mdbraber/pocket-sessions-server/internal/pc"
)

func testStore(t *testing.T) *Store {
	t.Helper()
	s, err := Open(filepath.Join(t.TempDir(), "test.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { s.Close() })
	if err := s.EnsureBootstrapUser(""); err != nil {
		t.Fatal(err)
	}
	return s
}

func equalMaps(a, b map[string]int64) bool {
	if len(a) != len(b) {
		return false
	}
	for k, v := range a {
		if b[k] != v {
			return false
		}
	}
	return true
}

func TestSessionLastWriterWins(t *testing.T) {
	s := testStore(t)

	_, _, err := s.ApplyChanges(1, Changes{Sessions: []Record{{UUID: "a", UpdatedAt: 200, Payload: json.RawMessage(`{"v":"new"}`)}}})
	if err != nil {
		t.Fatal(err)
	}
	// A stale write (older updatedAt) must not clobber.
	cursor, changed, err := s.ApplyChanges(1, Changes{Sessions: []Record{{UUID: "a", UpdatedAt: 100, Payload: json.RawMessage(`{"v":"old"}`)}}})
	if err != nil {
		t.Fatal(err)
	}
	if changed {
		t.Fatal("stale write reported as change")
	}
	out, err := s.ChangesSince(1, 0)
	if err != nil {
		t.Fatal(err)
	}
	if len(out.Sessions) != 1 || string(out.Sessions[0].Payload) != `{"v":"new"}` {
		t.Fatalf("stale write clobbered: %+v", out.Sessions)
	}
	if out.Cursor != cursor {
		t.Fatalf("cursor mismatch: %d vs %d", out.Cursor, cursor)
	}
}

func TestOfferedNeverRegresses(t *testing.T) {
	s := testStore(t)
	if _, _, err := s.ApplyChanges(1, Changes{Offered: map[string]int64{"pod": 500}}); err != nil {
		t.Fatal(err)
	}
	if _, _, err := s.ApplyChanges(1, Changes{Offered: map[string]int64{"pod": 300}}); err != nil {
		t.Fatal(err)
	}
	out, err := s.ChangesSince(1, 0)
	if err != nil {
		t.Fatal(err)
	}
	if out.Offered["pod"] != 500 {
		t.Fatalf("watermark regressed: %v", out.Offered)
	}
}

func TestLedgerUnionNewest(t *testing.T) {
	s := testStore(t)
	now := time.Now().UnixMilli()
	if _, _, err := s.ApplyChanges(1, Changes{Ledger: &SeenLedger{SeenAt: map[string]int64{"e1": now - 100, "e2": now - 100}, UnseenAt: map[string]int64{}}}); err != nil {
		t.Fatal(err)
	}
	// Second device: newer seen for e2, its own e3, no e1 — e1 must survive.
	if _, _, err := s.ApplyChanges(1, Changes{Ledger: &SeenLedger{SeenAt: map[string]int64{"e2": now, "e3": now - 50}, UnseenAt: map[string]int64{}}}); err != nil {
		t.Fatal(err)
	}
	out, err := s.ChangesSince(1, 0)
	if err != nil {
		t.Fatal(err)
	}
	want := map[string]int64{"e1": now - 100, "e2": now, "e3": now - 50}
	if out.Ledger == nil {
		t.Fatal("no ledger")
	}
	if seen, _ := out.Ledger.Maps(); !equalMaps(seen, want) {
		t.Fatalf("bad union: %+v", seen)
	}
}

// What the app receives is the document with both maps, exactly the shape it
// has always decoded — served from storage without a parse in between.
func TestLedgerWireFormat(t *testing.T) {
	s := testStore(t)
	now := time.Now().UnixMilli()
	if _, _, err := s.ApplyChanges(1, Changes{Ledger: &SeenLedger{SeenAt: map[string]int64{"e1": now}, UnseenAt: map[string]int64{"e2": now}}}); err != nil {
		t.Fatal(err)
	}
	out, err := s.ChangesSince(1, 0)
	if err != nil {
		t.Fatal(err)
	}
	body, err := json.Marshal(out)
	if err != nil {
		t.Fatal(err)
	}
	var wire struct {
		Cursor int64 `json:"cursor"`
		Ledger struct {
			SeenAt   map[string]int64 `json:"seenAt"`
			UnseenAt map[string]int64 `json:"unseenAt"`
		} `json:"seenLedger"`
	}
	if err := json.Unmarshal(body, &wire); err != nil {
		t.Fatalf("%v in %s", err, body)
	}
	if wire.Ledger.SeenAt["e1"] != now || wire.Ledger.UnseenAt["e2"] != now || len(wire.Ledger.SeenAt) != 1 {
		t.Errorf("wire ledger = %s", body)
	}
	// A ledger a client uploads still encodes the plain way.
	plain, _ := json.Marshal(Changes{Ledger: &SeenLedger{SeenAt: map[string]int64{"a": 1}, UnseenAt: map[string]int64{}}})
	if !strings.Contains(string(plain), `"seenLedger":{"seenAt":{"a":1},"unseenAt":{}}`) {
		t.Errorf("plain encoding = %s", plain)
	}
}

// A device re-sending the ledger the server already holds changes nothing:
// no new cursor, so no push and no re-download of the whole document.
func TestLedgerUnchangedUploadKeepsCursor(t *testing.T) {
	s := testStore(t)
	now := time.Now().UnixMilli()
	ledger := func() *SeenLedger {
		return &SeenLedger{SeenAt: map[string]int64{"e1": now, "e2": now}, UnseenAt: map[string]int64{"e3": now}}
	}
	first, changed, err := s.ApplyChanges(1, Changes{Ledger: ledger()})
	if err != nil || !changed {
		t.Fatalf("first upload: changed=%v err=%v", changed, err)
	}
	// The same again, a subset, and older stamps: none of it is news.
	for name, in := range map[string]*SeenLedger{
		"same":   ledger(),
		"subset": {SeenAt: map[string]int64{"e1": now}},
		"older":  {SeenAt: map[string]int64{"e1": now - 5000}, UnseenAt: map[string]int64{"e3": now - 1}},
	} {
		cursor, changed, err := s.ApplyChanges(1, Changes{Ledger: in})
		if err != nil || changed || cursor != first {
			t.Errorf("%s: cursor=%d (was %d) changed=%v err=%v", name, cursor, first, changed, err)
		}
	}
	if out, _ := s.ChangesSince(1, first); out.Ledger != nil || out.Cursor != first {
		t.Errorf("unchanged uploads produced a delta: %+v", out)
	}
	// A reopened store (cold cache) reaches the same verdict.
	if _, changed, _ := reopen(t, s).ApplyChanges(1, Changes{Ledger: ledger()}); changed {
		t.Error("cold cache: unchanged upload counted as a change")
	}
	// A genuinely new entry still merges and moves the cursor.
	cursor, changed, err := s.ApplyChanges(1, Changes{Ledger: &SeenLedger{SeenAt: map[string]int64{"e9": now}}})
	if err != nil || !changed || cursor <= first {
		t.Fatalf("new entry: cursor=%d changed=%v err=%v", cursor, changed, err)
	}
	out, _ := s.ChangesSince(1, first)
	if out.Ledger == nil {
		t.Fatal("no ledger after a real change")
	}
	if seen, unseen := out.Ledger.Maps(); len(seen) != 3 || unseen["e3"] != now {
		t.Errorf("merged ledger = %v / %v", seen, unseen)
	}
}

func reopen(t *testing.T, s *Store) *Store {
	t.Helper()
	var path string
	if err := s.db.QueryRow(`SELECT file FROM pragma_database_list WHERE name = 'main'`).Scan(&path); err != nil {
		t.Fatal(err)
	}
	again, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { again.Close() })
	return again
}

// Entries older than the retention window are ignored on the way in and
// dropped when the ledger is next written — the app would discard them anyway.
func TestLedgerPrunesBeyondRetention(t *testing.T) {
	s := testStore(t)
	now := time.Now().UnixMilli()
	ancient := time.Now().Add(-ledgerRetention - time.Hour).UnixMilli()
	// Stored before pruning existed: put an ancient entry straight in the table.
	if _, err := s.db.Exec(`INSERT INTO seen_ledger (user_id, payload, cursor) VALUES (1, ?, 1)`,
		`{"seenAt":{"old":`+jsonNumber(ancient)+`,"kept":`+jsonNumber(now)+`},"unseenAt":{}}`); err != nil {
		t.Fatal(err)
	}
	// An upload carrying only ancient entries is not a change.
	if _, changed, err := s.ApplyChanges(1, Changes{Ledger: &SeenLedger{SeenAt: map[string]int64{"older": ancient}}}); err != nil || changed {
		t.Fatalf("ancient upload: changed=%v err=%v", changed, err)
	}
	// The next real change rewrites the document without them.
	if _, changed, err := s.ApplyChanges(1, Changes{Ledger: &SeenLedger{SeenAt: map[string]int64{"new": now}}}); err != nil || !changed {
		t.Fatalf("real upload: changed=%v err=%v", changed, err)
	}
	out, _ := s.ChangesSince(1, 0)
	seen, _ := out.Ledger.Maps()
	if !equalMaps(seen, map[string]int64{"kept": now, "new": now}) {
		t.Errorf("ledger after prune = %v", seen)
	}
}

func jsonNumber(v int64) string { b, _ := json.Marshal(v); return string(b) }

// Re-uploading a record exactly as stored is not a change (no cursor, no
// push); the same stamp with different content still is, and so is a newer
// stamp — last writer wins as before. Sessions and presets alike.
func TestIdenticalReuploadIsNotAChange(t *testing.T) {
	s := testStore(t)
	rec := func(payload string, at int64) Changes {
		r := []Record{{UUID: "a", UpdatedAt: at, Payload: json.RawMessage(payload)}}
		return Changes{Sessions: r, Presets: r}
	}
	first, changed, err := s.ApplyChanges(1, rec(`{"v":1}`, 100))
	if err != nil || !changed {
		t.Fatalf("first: changed=%v err=%v", changed, err)
	}
	cursor, changed, err := s.ApplyChanges(1, rec(`{"v":1}`, 100))
	if err != nil || changed || cursor != first {
		t.Fatalf("identical re-upload: cursor=%d (was %d) changed=%v err=%v", cursor, first, changed, err)
	}
	if out, _ := s.ChangesSince(1, first); len(out.Sessions)+len(out.Presets) != 0 {
		t.Errorf("identical re-upload produced a delta: %+v", out)
	}
	if got, _ := s.Cursor(1); got != first {
		t.Errorf("Cursor = %d, want %d", got, first)
	}

	// Same stamp, different payload: applied (the later writer wins a tie).
	second, changed, _ := s.ApplyChanges(1, rec(`{"v":2}`, 100))
	if !changed || second <= first {
		t.Fatalf("same stamp, new payload: cursor=%d changed=%v", second, changed)
	}
	// Same stamp and payload, now deleted: applied.
	del := rec(`{"v":2}`, 100)
	del.Sessions[0].Deleted = true
	del.Presets = nil
	third, changed, _ := s.ApplyChanges(1, del)
	if !changed || third <= second {
		t.Fatalf("delete at the same stamp: cursor=%d changed=%v", third, changed)
	}
	// A newer stamp with the same payload still counts: it is a later write.
	fourth, changed, _ := s.ApplyChanges(1, Changes{Presets: []Record{{UUID: "a", UpdatedAt: 200, Payload: json.RawMessage(`{"v":2}`)}}})
	if !changed || fourth <= third {
		t.Fatalf("newer stamp: cursor=%d changed=%v", fourth, changed)
	}
	out, _ := s.ChangesSince(1, 0)
	if len(out.Sessions) != 1 || !out.Sessions[0].Deleted || len(out.Presets) != 1 || out.Presets[0].UpdatedAt != 200 {
		t.Errorf("final state = %+v", out)
	}
}

// Cursor is the one-row read of what ChangesSince reports.
func TestCursorQuery(t *testing.T) {
	s := testStore(t)
	if got, err := s.Cursor(1); err != nil || got != 0 {
		t.Fatalf("fresh cursor = %d err=%v", got, err)
	}
	if got, err := s.Cursor(42); err != nil || got != 0 {
		t.Fatalf("unknown user cursor = %d err=%v", got, err)
	}
	for i := range 3 {
		want, _, err := s.ApplyChanges(1, Changes{Offered: map[string]int64{"pod": int64(100 + i)}})
		if err != nil {
			t.Fatal(err)
		}
		got, err := s.Cursor(1)
		full, _ := s.ChangesSince(1, 0)
		if err != nil || got != want || got != full.Cursor {
			t.Fatalf("cursor = %d, ApplyChanges said %d, ChangesSince %d (err=%v)", got, want, full.Cursor, err)
		}
	}
}

// Token lookups are cached, and the cache never outlives a change to the
// tokens: a new token works at once, a revoked one stops at once.
func TestTokenCacheInvalidation(t *testing.T) {
	s := testStore(t)
	if id, err := s.UserForToken("nope"); err != nil || id != 0 {
		t.Fatalf("unknown token = %d err=%v", id, err)
	}
	token, err := s.CreateToken(1, "device:test")
	if err != nil {
		t.Fatal(err)
	}
	for range 2 { // second read is served from the cache
		if id, err := s.UserForToken(token); err != nil || id != 1 {
			t.Fatalf("token = %d err=%v", id, err)
		}
	}
	// Proof the cache is in play: with the row gone behind its back, the
	// lookup still answers...
	if _, err := s.db.Exec(`DELETE FROM tokens WHERE token = ?`, token); err != nil {
		t.Fatal(err)
	}
	if id, _ := s.UserForToken(token); id != 1 {
		t.Fatal("lookup was not served from the cache")
	}
	// ...until any token write through the store, which drops it.
	other, err := s.CreateToken(1, "device:other")
	if err != nil {
		t.Fatal(err)
	}
	if id, _ := s.UserForToken(token); id != 0 {
		t.Error("deleted token still authenticates after the cache was invalidated")
	}
	// Revoking takes effect immediately, even for a token just looked up.
	if id, _ := s.UserForToken(other); id != 1 {
		t.Fatal("second token does not authenticate")
	}
	if err := s.RevokeToken(other); err != nil {
		t.Fatal(err)
	}
	if id, _ := s.UserForToken(other); id != 0 {
		t.Error("revoked token still authenticates")
	}
	// The bootstrap token (created through EnsureBootstrapUser) resolves, and
	// unknown tokens are never remembered.
	if err := s.EnsureBootstrapUser("boot"); err != nil {
		t.Fatal(err)
	}
	if id, _ := s.UserForToken("boot"); id != 1 {
		t.Error("bootstrap token does not authenticate")
	}
	s.tokenMu.Lock()
	_, cachedMiss := s.tokenCache["nope"]
	s.tokenMu.Unlock()
	if cachedMiss {
		t.Error("a miss was cached")
	}
	// An entry past its TTL is read again.
	s.tokenMu.Lock()
	s.tokenCache["boot"] = cachedToken{userID: 99, expires: time.Now().Add(-time.Second)}
	s.tokenMu.Unlock()
	if id, _ := s.UserForToken("boot"); id != 1 {
		t.Errorf("expired entry served: %d", id)
	}
}

// Readers do not queue behind a writer: with a write transaction open, a
// read on the pool still answers (and sees the last committed state).
func TestReadsDoNotWaitForWriter(t *testing.T) {
	s := testStore(t)
	if _, _, err := s.ApplyChanges(1, Changes{Offered: map[string]int64{"pod": 1}}); err != nil {
		t.Fatal(err)
	}
	tx, err := s.db.Begin()
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback()
	if _, err := tx.Exec(`UPDATE meta SET cursor = 999 WHERE user_id = 1`); err != nil {
		t.Fatal(err)
	}
	done := make(chan int64, 1)
	go func() { c, _ := s.Cursor(1); done <- c }()
	select {
	case got := <-done:
		if got != 1 {
			t.Errorf("reader saw %d, want the committed 1", got)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("read waited for the open write transaction")
	}
	// And the read pool cannot write.
	if _, err := s.rdb.Exec(`UPDATE meta SET cursor = 5`); err == nil {
		t.Error("read pool accepted a write")
	}
}

// The enclosure index is only rewritten for podcasts whose rows changed.
func TestSaveEpisodeEnclosuresSkipsUnchanged(t *testing.T) {
	s := testStore(t)
	catalog := map[string][]EpisodeEnclosure{
		"p1": {{EpisodeUUID: "a", URL: "https://x/a.mp3"}, {EpisodeUUID: "b", URL: "https://x/b.mp3"}},
		"p2": {{EpisodeUUID: "c", URL: "https://x/c.mp3"}},
	}
	if err := s.SaveEpisodeEnclosures(1, catalog); err != nil {
		t.Fatal(err)
	}
	if _, err := s.db.Exec(`UPDATE episode_enclosures SET updated_at = 'marker'`); err != nil {
		t.Fatal(err)
	}
	// p1 unchanged, p2 drops c and gains d.
	catalog["p2"] = []EpisodeEnclosure{{EpisodeUUID: "d", URL: "https://x/d.mp3"}}
	if err := s.SaveEpisodeEnclosures(1, catalog); err != nil {
		t.Fatal(err)
	}
	stamps := map[string]string{}
	rows, err := s.db.Query(`SELECT episode_uuid, updated_at FROM episode_enclosures WHERE user_id = 1`)
	if err != nil {
		t.Fatal(err)
	}
	defer rows.Close()
	for rows.Next() {
		var uuid, at string
		if err := rows.Scan(&uuid, &at); err != nil {
			t.Fatal(err)
		}
		stamps[uuid] = at
	}
	if len(stamps) != 3 || stamps["a"] != "marker" || stamps["b"] != "marker" {
		t.Errorf("unchanged podcast was rewritten: %v", stamps)
	}
	if _, gone := stamps["c"]; gone || stamps["d"] == "" || stamps["d"] == "marker" {
		t.Errorf("changed podcast not replaced: %v", stamps)
	}
	// A changed URL counts as a change.
	catalog["p1"][0].URL = "https://x/a2.mp3"
	if err := s.SaveEpisodeEnclosures(1, catalog); err != nil {
		t.Fatal(err)
	}
	if url, _ := s.EnclosureURL(1, "a"); url != "https://x/a2.mp3" {
		t.Errorf("url = %q", url)
	}
	var plan string
	if err := s.db.QueryRow(`EXPLAIN QUERY PLAN SELECT episode_uuid, url FROM episode_enclosures WHERE user_id = 1 AND podcast_uuid = 'p1'`).Scan(new(int), new(int), new(int), &plan); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(plan, "idx_enclosures_podcast") {
		t.Errorf("per-podcast lookup does not use the index: %s", plan)
	}
}

// The episode watcher's narrowed ledger lookup answers exactly what the
// whole-table read did.
func TestSeenEpisodesPerPodcast(t *testing.T) {
	s := testStore(t)
	if seen, seeded, err := s.SeenEpisodes(1, "p1", []string{"a", "b"}); err != nil || seeded || len(seen) != 0 {
		t.Fatalf("empty ledger: seen=%v seeded=%v err=%v", seen, seeded, err)
	}
	if err := s.MarkEpisodesSeen(1, "p1", []string{"a", "b"}); err != nil {
		t.Fatal(err)
	}
	many := []string{"a", "zz"}
	for i := range 1200 { // more than one IN-list chunk
		many = append(many, "x"+jsonNumber(int64(i)))
	}
	many = append(many, "b")
	seen, seeded, err := s.SeenEpisodes(1, "p1", many)
	if err != nil || !seeded || len(seen) != 2 || !seen["a"] || !seen["b"] {
		t.Fatalf("seen=%v seeded=%v err=%v", seen, seeded, err)
	}
	// An episode recorded under another podcast still counts as seen (it
	// must not alert again), while that podcast itself is not seeded.
	seen, seeded, _ = s.SeenEpisodes(1, "p2", []string{"a"})
	if seeded || !seen["a"] {
		t.Errorf("other podcast: seen=%v seeded=%v", seen, seeded)
	}
	if _, seeded, _ := s.SeenEpisodes(2, "p1", []string{"a"}); seeded {
		t.Error("another user's ledger leaked")
	}
}

func TestCatalogStateRoundTrip(t *testing.T) {
	s := testStore(t)
	if err := s.SaveCatalogStates(1, map[string]CatalogState{"p1": {ETag: `"v1"`, BodyHash: "h1"}}); err != nil {
		t.Fatal(err)
	}
	if err := s.SaveCatalogStates(1, map[string]CatalogState{"p1": {ETag: `"v2"`, LastModified: "lm", BodyHash: "h2"}, "p2": {BodyHash: "h"}}); err != nil {
		t.Fatal(err)
	}
	states, err := s.CatalogStates(1)
	if err != nil || len(states) != 2 || states["p1"] != (CatalogState{ETag: `"v2"`, LastModified: "lm", BodyHash: "h2"}) {
		t.Fatalf("states = %+v err=%v", states, err)
	}
}

// The single-statement replica merge keeps every rule of the old
// read-merge-write: sparse fields keep what was known, an explicit zero
// position is a position, flags keep their value when not carried, and the
// raw blob restarts past its cap.
func TestReplicaUpsertMergeRules(t *testing.T) {
	s := testStore(t)
	row := func() (played, status, duration, archived, starred int64, raw []byte, source string) {
		t.Helper()
		if err := s.db.QueryRow(`SELECT played_up_to, playing_status, duration, archived, starred, raw, source
FROM pc_replica WHERE user_id = 1 AND kind = 'episode' AND uuid = 'e1'`).
			Scan(&played, &status, &duration, &archived, &starred, &raw, &source); err != nil {
			t.Fatal(err)
		}
		return
	}
	up := func(source string, e pc.EpisodeProgress) {
		t.Helper()
		e.EpisodeUUID = "e1"
		if err := s.UpsertReplicaEpisodes(1, source, []pc.EpisodeProgress{e}); err != nil {
			t.Fatal(err)
		}
	}
	// First sight with flags not carried: they start at 0, raw is stored.
	up("poll", pc.EpisodeProgress{PodcastUUID: "p1", PlayedUpTo: 100, PlayingStatus: 2, Duration: 900, Archived: -1, Starred: -1, Raw: []byte{1}})
	if played, status, duration, archived, starred, raw, _ := row(); played != 100 || status != 2 || duration != 900 || archived != 0 || starred != 0 || string(raw) != "\x01" {
		t.Fatalf("insert: %d %d %d %d %d %v", played, status, duration, archived, starred, raw)
	}
	// Flags set; nothing else carried.
	up("relay-req", pc.EpisodeProgress{Archived: 1, Starred: 1})
	if played, status, duration, archived, starred, raw, source := row(); played != 100 || status != 2 || duration != 900 || archived != 1 || starred != 1 || string(raw) != "\x01" || source != "relay-req" {
		t.Fatalf("flags: %d %d %d %d %d %v %s", played, status, duration, archived, starred, raw, source)
	}
	// A zero position without HasPlayedUpTo is an omission; with it, a reset.
	up("poll", pc.EpisodeProgress{Archived: -1, Starred: -1})
	if played, _, _, archived, starred, _, _ := row(); played != 100 || archived != 1 || starred != 1 {
		t.Fatalf("omission changed state: %d %d %d", played, archived, starred)
	}
	up("poll", pc.EpisodeProgress{HasPlayedUpTo: true, PlayingStatus: 1, Archived: 0, Starred: -1, Raw: []byte{2}})
	if played, status, _, archived, starred, raw, _ := row(); played != 0 || status != 1 || archived != 0 || starred != 1 || string(raw) != "\x01\x02" {
		t.Fatalf("mark unplayed: %d %d %d %d %v", played, status, archived, starred, raw)
	}
	// Past the cap the blob restarts from the newest record.
	big := bytes.Repeat([]byte{7}, rawMergeCap)
	up("poll", pc.EpisodeProgress{Archived: -1, Starred: -1, Raw: big})
	if _, _, _, _, _, raw, _ := row(); !bytes.Equal(raw, big) {
		t.Fatalf("raw past the cap: %d bytes", len(raw))
	}
	// Non-episode records: an identical one is not rewritten.
	rec := []pc.RawRecord{{Kind: "podcast", UUID: "p1", Raw: []byte{9}}}
	if err := s.UpsertReplicaRecords(1, "poll", rec); err != nil {
		t.Fatal(err)
	}
	if err := s.UpsertReplicaRecords(1, "relay-resp", rec); err != nil {
		t.Fatal(err)
	}
	var source string
	_ = s.db.QueryRow(`SELECT source FROM pc_replica WHERE kind = 'podcast' AND uuid = 'p1'`).Scan(&source)
	if source != "poll" {
		t.Errorf("identical record rewritten (source %q)", source)
	}
	rec[0].Raw = []byte{9, 9}
	_ = s.UpsertReplicaRecords(1, "relay-resp", rec)
	_ = s.db.QueryRow(`SELECT source FROM pc_replica WHERE kind = 'podcast' AND uuid = 'p1'`).Scan(&source)
	if source != "relay-resp" {
		t.Errorf("changed record not stored (source %q)", source)
	}
}

// One commit carries baseline, events, cursor and the replica merge.
func TestCommitProgressFoldsReplica(t *testing.T) {
	s := testStore(t)
	episodes := []pc.EpisodeProgress{{EpisodeUUID: "e1", PodcastUUID: "p1", PlayedUpTo: 40, PlayingStatus: 2, Archived: -1, Starred: -1}}
	err := s.CommitProgress(1,
		[]EpisodeProgress{{EpisodeUUID: "e1", PodcastUUID: "p1", PlayedUpTo: 40, PlayingStatus: 2}},
		[]OutboxEvent{{UserID: 1, EpisodeUUID: "e1", Payload: []byte(`{}`)}}, 77,
		ReplicaBatch{Source: "poll", Episodes: episodes, Others: []pc.RawRecord{{Kind: "folder", UUID: "f1", Raw: []byte{1}}}})
	if err != nil {
		t.Fatal(err)
	}
	baseline, err := s.EpisodeProgressFor(1, []string{"e1", "missing"})
	if err != nil || len(baseline) != 1 || baseline["e1"].PlayedUpTo != 40 {
		t.Fatalf("baseline = %+v err=%v", baseline, err)
	}
	if all, _ := s.AllEpisodeProgress(1); len(all) != 1 || all["e1"] != baseline["e1"] {
		t.Errorf("EpisodeProgressFor disagrees with AllEpisodeProgress: %+v vs %+v", baseline, all)
	}
	status, _ := s.ReplicaStatus(1)
	pending, _ := s.PendingHookEvents(10)
	cursor, _ := s.ProgressCursor(1)
	if status.Episodes != 1 || status.OtherRecords != 1 || len(pending) != 1 || cursor != 77 {
		t.Errorf("replica=%+v pending=%d cursor=%d", status, len(pending), cursor)
	}
}

func TestDeltaCursor(t *testing.T) {
	s := testStore(t)
	c1, _, err := s.ApplyChanges(1, Changes{Sessions: []Record{{UUID: "a", UpdatedAt: 1, Payload: json.RawMessage(`{}`)}}})
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := s.ApplyChanges(1, Changes{Sessions: []Record{{UUID: "b", UpdatedAt: 2, Payload: json.RawMessage(`{}`)}}}); err != nil {
		t.Fatal(err)
	}
	out, err := s.ChangesSince(1, c1)
	if err != nil {
		t.Fatal(err)
	}
	if len(out.Sessions) != 1 || out.Sessions[0].UUID != "b" {
		t.Fatalf("delta wrong: %+v", out.Sessions)
	}
}

func TestFindEpisodesByEnclosure(t *testing.T) {
	s := testStore(t)
	// One video published as an audio and a video episode in different feeds.
	err := s.SaveEpisodeEnclosures(1, map[string][]EpisodeEnclosure{
		"p1": {
			{EpisodeUUID: "e1", URL: "https://media.example/enclosure/qyPCVqFUyDo.m4a"},
			{EpisodeUUID: "e2", URL: "https://media.example/enclosure/Tn4iP3H3TXI.m4a"},
		},
		"p2": {
			{EpisodeUUID: "e3", URL: "https://media.example/enclosure/Tn4iP3H3TXI.mp4"},
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	hits, err := s.FindEpisodesByEnclosure(1, "Tn4iP3H3TXI")
	if err != nil || len(hits) != 2 || hits[0].EpisodeUUID != "e2" || hits[1].EpisodeUUID != "e3" {
		t.Fatalf("find = %+v err=%v, want e2 and e3", hits, err)
	}
	if hits[1].PodcastUUID != "p2" {
		t.Errorf("podcast = %q, want p2", hits[1].PodcastUUID)
	}
	hits, err = s.FindEpisodesByEnclosure(1, "nosuchvideo")
	if err != nil || len(hits) != 0 {
		t.Fatalf("miss should be empty, got %+v err=%v", hits, err)
	}

	// Refreshing p1 replaces its rows: an episode the feed dropped stops
	// resolving, while p2 (not refreshed this round) keeps its rows.
	if err := s.SaveEpisodeEnclosures(1, map[string][]EpisodeEnclosure{
		"p1": {{EpisodeUUID: "e1", URL: "https://media.example/enclosure/qyPCVqFUyDo.m4a"}},
	}); err != nil {
		t.Fatal(err)
	}
	hits, _ = s.FindEpisodesByEnclosure(1, "Tn4iP3H3TXI")
	if len(hits) != 1 || hits[0].EpisodeUUID != "e3" {
		t.Fatalf("after refresh = %+v, want only e3", hits)
	}
}

// A poll commits baseline, queued events and cursor together, and the cursor
// never moves backwards (a slower overlapping writer can't rewind it).
func TestCommitProgressPollAndOutbox(t *testing.T) {
	s := testStore(t)
	events := []OutboxEvent{{EpisodeUUID: "e1", Payload: []byte(`{"event":"completed"}`)}}
	if err := s.CommitProgressPoll(1, []EpisodeProgress{{EpisodeUUID: "e1", PlayingStatus: 3, Reopened: 0}}, events, 500); err != nil {
		t.Fatal(err)
	}
	if err := s.SetProgressCursor(1, 400); err != nil {
		t.Fatal(err)
	}
	if cursor, _ := s.ProgressCursor(1); cursor != 500 {
		t.Errorf("cursor = %d, want 500 (never backwards)", cursor)
	}
	pending, err := s.PendingHookEvents(10)
	if err != nil || len(pending) != 1 || pending[0].EpisodeUUID != "e1" || pending[0].UserID != 1 {
		t.Fatalf("pending = %+v err=%v", pending, err)
	}
	if err := s.DeleteHookEvent(pending[0].ID); err != nil {
		t.Fatal(err)
	}
	if pending, _ = s.PendingHookEvents(10); len(pending) != 0 {
		t.Fatalf("delivered event still queued: %+v", pending)
	}
	// A user without a meta row still gets a cursor.
	if err := s.SetProgressCursor(2, 42); err != nil {
		t.Fatal(err)
	}
	if cursor, err := s.ProgressCursor(2); err != nil || cursor != 42 {
		t.Errorf("user 2 cursor = %d err=%v, want 42", cursor, err)
	}
}

func TestReplicaMergeAndLedger(t *testing.T) {
	s := testStore(t)

	// Full record first, then a sparse update — merged columns, concatenated raw.
	full := pc.EpisodeProgress{
		EpisodeUUID: "e1", PodcastUUID: "p1",
		PlayedUpTo: 100, PlayingStatus: 2, Duration: 900,
		Archived: 0, Starred: -1, Raw: []byte{0x01, 0x02},
	}
	if err := s.UpsertReplicaEpisodes(1, "seed-sync", []pc.EpisodeProgress{full}); err != nil {
		t.Fatal(err)
	}
	sparse := pc.EpisodeProgress{
		EpisodeUUID: "e1", PlayingStatus: 3,
		Archived: 1, Starred: -1, Raw: []byte{0x03},
	}
	if err := s.UpsertReplicaEpisodes(1, "relay-req", []pc.EpisodeProgress{sparse}); err != nil {
		t.Fatal(err)
	}
	var podcast string
	var played, status, archived int64
	var raw []byte
	err := s.db.QueryRow(`SELECT podcast_uuid, played_up_to, playing_status, archived, raw
FROM pc_replica WHERE user_id=1 AND kind='episode' AND uuid='e1'`).
		Scan(&podcast, &played, &status, &archived, &raw)
	if err != nil {
		t.Fatal(err)
	}
	if podcast != "p1" || played != 100 || status != 3 || archived != 1 {
		t.Errorf("merged = %s/%d/%d/%d", podcast, played, status, archived)
	}
	if string(raw) != "\x01\x02\x03" {
		t.Errorf("raw not concatenated: %v", raw)
	}

	// The ledger accumulates and never regresses modified_at.
	entries := []pc.HistoryEntry{{EpisodeUUID: "e1", PodcastUUID: "p1", Title: "T", ModifiedAt: 200}}
	if err := s.UpsertHistoryLedger(1, entries); err != nil {
		t.Fatal(err)
	}
	if err := s.UpsertHistoryLedger(1, []pc.HistoryEntry{{EpisodeUUID: "e1", ModifiedAt: 50}}); err != nil {
		t.Fatal(err)
	}
	ledger, err := s.HistoryLedger(1, 10)
	if err != nil || len(ledger) != 1 {
		t.Fatalf("ledger = %v err=%v", ledger, err)
	}
	if ledger[0].ModifiedAt != 200 || ledger[0].Title != "T" {
		t.Errorf("ledger entry regressed: %+v", ledger[0])
	}

	status2, err := s.ReplicaStatus(1)
	if err != nil || status2.Episodes != 1 || status2.Played != 1 || status2.Archived != 1 || status2.LedgerEntries != 1 {
		t.Errorf("status = %+v err=%v", status2, err)
	}
}

// Removing one entry in the app removes it from the ledger; "clear all" does
// not wipe the ledger (outliving PC's window is its purpose).
func TestHistoryLedgerRemovals(t *testing.T) {
	s := testStore(t)
	if err := s.UpsertHistoryLedger(1, []pc.HistoryEntry{
		{EpisodeUUID: "e1", ModifiedAt: 1}, {EpisodeUUID: "e2", ModifiedAt: 2},
	}); err != nil {
		t.Fatal(err)
	}
	if err := s.UpsertHistoryLedger(1, []pc.HistoryEntry{
		{EpisodeUUID: "e1", Action: pc.HistoryActionDelete},
		{EpisodeUUID: "e2", Action: pc.HistoryActionClearAll},
	}); err != nil {
		t.Fatal(err)
	}
	ledger, err := s.HistoryLedger(1, 10)
	if err != nil || len(ledger) != 1 || ledger[0].EpisodeUUID != "e2" {
		t.Fatalf("ledger = %+v err=%v, want only e2", ledger, err)
	}
}
