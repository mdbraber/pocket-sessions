package api

import (
	"bytes"
	"compress/gzip"
	"context"
	"io"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/mdbraber/pocket-sessions-server/internal/pc"
)

// The Pocket Casts API relay: the fork points its PC API base at
// /pcapi/... and PCS forwards the bytes untouched to api.pocketcasts.com,
// parsing a COPY of the interesting exchanges into the replica. This is the
// push path of the sync architecture: the app's own traffic is the event
// stream, no polling involved. Observation only — routing decisions, hooks
// and the watcher are unaffected (a parse failure can never corrupt the
// passthrough).
//
// Auth: the Authorization header is the app's own PC token and passes
// through verbatim. The relay itself is gated by X-PCS-Proxy-Token (a PCS
// device/operator token) so this is not an open proxy.

// Overridable for tests.
var relayUpstream = "https://api.pocketcasts.com"

var relayBodyCap int64 = 64 << 20 // var so tests can shrink it

// At most this many relayed exchanges in flight: each holds its request body
// (up to relayBodyCap) and, for the endpoints the observer parses, a copy of
// the response.
var relaySlots = make(chan struct{}, 8)

// One client for every relayed request, on the transport all Pocket Casts
// calls share, so the app's sync reuses a warm connection. Redirects pass
// through to the client as they are: following them here would turn a
// redirected POST into a body-less GET.
var relayClient = &http.Client{
	Timeout:       90 * time.Second,
	Transport:     pc.Transport,
	CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
}

// Observation limits: this many exchanges parsed at once, and this much
// waiting to be. An exchange that doesn't fit is not observed (and logged) —
// the relay handler never waits for the observer.
var (
	observeWorkers          = 4
	observeQueueLen         = 64
	observeQueueBytes int64 = 256 << 20
)

// Hop-by-hop headers that must not be forwarded either way.
var hopHeaders = []string{
	"Connection", "Keep-Alive", "Proxy-Authenticate", "Proxy-Authorization",
	"Te", "Trailer", "Transfer-Encoding", "Upgrade",
}

func (s *Server) handleRelay(w http.ResponseWriter, r *http.Request) {
	token := r.Header.Get("X-PCS-Proxy-Token")
	userID := int64(0)
	if token != "" {
		if id, err := s.store.UserForToken(token); err == nil {
			userID = id
		}
	}
	if userID == 0 {
		// Loud on purpose: a misconfigured client shows up here, and silence
		// here plus silence at Caddy means traffic never arrived at all.
		s.logger.Warn("relay: unauthorized", "path", r.URL.Path, "hasToken", token != "")
		http.Error(w, "relay unauthorized", http.StatusUnauthorized)
		return
	}

	path := strings.TrimPrefix(r.URL.Path, "/pcapi")
	if path == "" || path[0] != '/' {
		http.Error(w, "bad path", http.StatusBadRequest)
		return
	}

	select {
	case relaySlots <- struct{}{}:
	case <-r.Context().Done():
		return
	}
	held := true
	release := func() {
		if held {
			held = false
			<-relaySlots
		}
	}
	defer release()

	// Read one byte past the cap so an oversized body is refused rather than
	// silently truncated and forwarded.
	reqBody, err := io.ReadAll(io.LimitReader(r.Body, relayBodyCap+1))
	if err != nil {
		http.Error(w, "request read failed", http.StatusBadRequest)
		return
	}
	if int64(len(reqBody)) > relayBodyCap {
		http.Error(w, "request body too large", http.StatusRequestEntityTooLarge)
		return
	}

	upstreamURL := relayUpstream + path
	if r.URL.RawQuery != "" {
		upstreamURL += "?" + r.URL.RawQuery
	}
	upReq, err := http.NewRequestWithContext(r.Context(), r.Method, upstreamURL, bytes.NewReader(reqBody))
	if err != nil {
		http.Error(w, "relay build failed", http.StatusInternalServerError)
		return
	}
	upReq.Header = r.Header.Clone()
	upReq.Header.Del("X-PCS-Proxy-Token")
	// Compression contract: forwarding the client's Accept-Encoding verbatim
	// once made the observer parse gzip bytes to zero records (Go only
	// auto-decompresses when IT added the header). Stripping it fixed
	// observation but shipped ~8× the bytes to the phone. The robust middle:
	// constrain negotiation to gzip — the passthrough stays compressed and
	// byte-identical for the client, and the observer decompresses its own
	// copy (guided by Content-Encoding below). Constraining matters because a
	// client may offer brotli, which we cannot decode for observation.
	if upReq.Header.Get("Accept-Encoding") != "" {
		upReq.Header.Set("Accept-Encoding", "gzip")
	}
	// Headers named in Connection are hop-by-hop too.
	for _, field := range upReq.Header.Values("Connection") {
		for _, name := range strings.Split(field, ",") {
			if name = strings.TrimSpace(name); name != "" {
				upReq.Header.Del(name)
			}
		}
	}
	for _, h := range hopHeaders {
		upReq.Header.Del(h)
	}
	// Pocket Casts' API authenticates by bearer token; cookies and the
	// client's address (added by Caddy) have no business upstream.
	for _, h := range []string{"Cookie", "X-Forwarded-For", "X-Forwarded-Host", "X-Forwarded-Proto", "X-Real-Ip", "Forwarded"} {
		upReq.Header.Del(h)
	}
	upReq.Host = ""

	resp, err := relayClient.Do(upReq)
	if err != nil {
		s.logger.Warn("relay: upstream unreachable", "path", path, "err", err)
		http.Error(w, "upstream unreachable", http.StatusBadGateway)
		return
	}
	defer resp.Body.Close()

	header := w.Header()
	for k, vs := range resp.Header {
		if isHopHeader(k) {
			continue
		}
		for _, v := range vs {
			header.Add(k, v)
		}
	}
	w.WriteHeader(resp.StatusCode)

	// The response streams to the client as it arrives; the observer gets a
	// copy on the side, and only of the exchanges it parses.
	observed := resp.StatusCode == http.StatusOK && observesPath(path)
	var tee *cappedCopy
	if observed && parsesBodies(path) {
		tee = &cappedCopy{}
	}
	respBytes, streamErr := streamRelay(w, resp.Body, tee)
	s.logger.Info("relay", "path", path, "status", resp.StatusCode,
		"reqBytes", len(reqBody), "respBytes", respBytes)
	if streamErr != nil {
		s.logger.Warn("relay: stream cut short", "path", path, "err", streamErr)
		// The status line is long gone; abort the connection so the client
		// sees a failed transfer, not a complete-looking short body.
		panic(http.ErrAbortHandler)
	}
	if !observed {
		return
	}

	// Observation is off the hot path and never holds the handler: the relay
	// slot goes back first, and the hand-off does not wait.
	release()
	job := observeJob{userID: userID, path: path, respEncoding: resp.Header.Get("Content-Encoding")}
	if tee != nil {
		job.reqBody = reqBody
		if tee.over {
			s.logger.Warn("relay: response over the cap, not observed", "path", path, "respBytes", respBytes)
		} else {
			job.respBody = tee.buf.Bytes()
		}
	}
	if !s.observe.offer(s, job) {
		s.logger.Warn("relay: observer busy, exchange not observed", "path", path,
			"reqBytes", len(job.reqBody), "respBytes", len(job.respBody))
		// What the observer would have learned from the app's records is
		// lost; what Pocket Casts now holds is not — poll for it.
		s.triggerRelayPoll(userID)
	}
}

// observesPath: the exchanges observeRelay acts on at all.
func observesPath(path string) bool {
	return parsesBodies(path) || strings.HasPrefix(path, "/sync/")
}

// parsesBodies: the exchanges whose bodies observeRelay parses.
func parsesBodies(path string) bool {
	switch path {
	case "/user/sync/update", "/history/sync", "/user/podcast/episodes", "/sync/update_episode":
		return true
	}
	return false
}

// cappedCopy keeps the observer's copy of a streamed response, up to
// relayBodyCap; past that the copy is dropped (the stream itself goes on).
type cappedCopy struct {
	buf  bytes.Buffer
	over bool
}

func (c *cappedCopy) add(p []byte) {
	if c == nil || c.over {
		return
	}
	if int64(c.buf.Len()+len(p)) > relayBodyCap {
		c.over, c.buf = true, bytes.Buffer{}
		return
	}
	c.buf.Write(p)
}

// streamRelay copies the upstream body to the client chunk by chunk, flushing
// as it goes so the first bytes leave before the last arrive.
func streamRelay(w http.ResponseWriter, body io.Reader, tee *cappedCopy) (int64, error) {
	flusher, _ := w.(http.Flusher)
	buf := make([]byte, 32<<10)
	var total int64
	for {
		n, err := body.Read(buf)
		if n > 0 {
			total += int64(n)
			if _, wErr := w.Write(buf[:n]); wErr != nil {
				return total, wErr
			}
			tee.add(buf[:n])
			if flusher != nil {
				flusher.Flush()
			}
		}
		if err == io.EOF {
			return total, nil
		}
		if err != nil {
			return total, err
		}
	}
}

// observeJob is one relayed exchange waiting to be parsed.
type observeJob struct {
	userID       int64
	path         string
	reqBody      []byte
	respBody     []byte
	respEncoding string
}

func (j observeJob) size() int64 { return int64(len(j.reqBody) + len(j.respBody)) }

// observeQueue hands exchanges to a few workers. Bounded in count and in
// bytes; workers start on demand and exit when the queue is empty.
type observeQueue struct {
	once sync.Once
	jobs chan observeJob

	mu      sync.Mutex
	workers int
	bytes   int64
}

// offer queues a job without ever waiting; false means it did not fit.
func (q *observeQueue) offer(s *Server, job observeJob) bool {
	q.once.Do(func() { q.jobs = make(chan observeJob, observeQueueLen) })
	q.mu.Lock()
	defer q.mu.Unlock()
	if q.bytes+job.size() > observeQueueBytes {
		return false
	}
	select {
	case q.jobs <- job:
	default:
		return false
	}
	q.bytes += job.size()
	if q.workers < observeWorkers {
		q.workers++
		go q.work(s)
	}
	return true
}

func (q *observeQueue) work(s *Server) {
	for {
		q.mu.Lock()
		var job observeJob
		select {
		case job = <-q.jobs:
		default:
			q.workers--
			q.mu.Unlock()
			return
		}
		q.mu.Unlock()
		s.observeRelay(job.userID, job.path, job.reqBody, job.respBody, job.respEncoding)
		q.mu.Lock()
		q.bytes -= job.size()
		q.mu.Unlock()
	}
}

func isHopHeader(name string) bool {
	for _, h := range hopHeaders {
		if strings.EqualFold(h, name) {
			return true
		}
	}
	return false
}

// maybeGunzip unpacks a gzip body for observation — trusted first by the
// declared Content-Encoding, with the magic bytes (1f 8b) as fallback for
// bodies compressed without a header in reach (e.g. request side).
func maybeGunzip(body []byte, declaredEncoding string) []byte {
	gzipDeclared := strings.Contains(strings.ToLower(declaredEncoding), "gzip")
	gzipMagic := len(body) >= 2 && body[0] == 0x1f && body[1] == 0x8b
	if !gzipDeclared && !gzipMagic {
		return body
	}
	zr, err := gzip.NewReader(bytes.NewReader(body))
	if err != nil {
		return body
	}
	defer zr.Close()
	plain, err := io.ReadAll(io.LimitReader(zr, relayBodyCap))
	if err != nil {
		return body
	}
	return plain
}

// observeRelay parses a copy of the exchange into the replica. Best effort:
// every failure is logged and swallowed.
func (s *Server) observeRelay(userID int64, path string, reqBody, respBody []byte, respEncoding string) {
	defer func() {
		if r := recover(); r != nil {
			s.logger.Warn("relay observe panic", "path", path, "recover", r)
		}
	}()
	reqBody = maybeGunzip(reqBody, "")
	respBody = maybeGunzip(respBody, respEncoding)
	switch path {
	case "/user/sync/update":
		// The request carries the app's OUTGOING records — actions are visible
		// here the moment the app syncs, before any poll.
		reqSync, reqErr := pc.ParseSyncRequestRecords(reqBody)
		if reqErr == nil {
			s.observeAppRecords(userID, reqSync.Episodes)
			if err := s.store.UpsertReplicaRecords(userID, "relay-req", reqSync.Others); err != nil {
				s.logger.Warn("relay: replica records", "source", "relay-req", "err", err)
			}
		}
		respSync, respErr := pc.ParseProgressResponseExported(respBody)
		if respErr == nil {
			s.feedReplica(userID, "relay-resp", respSync)
		}
		// Diagnosis breadcrumb: live app bodies were observed parsing to zero
		// records while synthetic ones parse fine — keep the outcome visible.
		s.logger.Info("relay observe sync",
			"reqEpisodes", len(reqSync.Episodes), "reqOthers", len(reqSync.Others), "reqErr", reqErr != nil,
			"respEpisodes", len(respSync.Episodes), "respOthers", len(respSync.Others), "respErr", respErr != nil)
		// A sync through the relay is the perfect hook trigger: the app just
		// wrote its changes (or fetched other devices'), so poll PC now and
		// let hooks fire in seconds — the 15m tick becomes pure backstop.
		s.triggerRelayPoll(userID)
	case "/history/sync":
		if history, err := pc.ParseHistoryResponse(respBody); err == nil {
			if err := s.store.UpsertHistoryLedger(userID, history.Entries); err != nil {
				s.logger.Warn("relay: ledger", "err", err)
			}
		}
	case "/user/podcast/episodes":
		podcastUUID := pc.ParseUUIDRequest(reqBody)
		if episodes, err := pc.ParseSyncEpisodesResponse(respBody, podcastUUID); err == nil {
			if err := s.store.UpsertReplicaEpisodes(userID, "relay-resp", episodes); err != nil {
				s.logger.Warn("relay: episodes", "err", err)
			}
		}
	case "/sync/update_episode":
		// The app's immediate position sync for the playing episode — the
		// hottest signal there is.
		if episode, err := pc.ParseUpdateEpisodeRequest(reqBody); err == nil && episode.EpisodeUUID != "" {
			s.observeAppRecords(userID, []pc.EpisodeProgress{episode})
		}
		s.triggerRelayPoll(userID)
	default:
		// Any other /sync/* endpoint (star, archive variants, …) still means
		// "episode state just changed" — poll so hooks fire, even without a
		// dedicated parser.
		if strings.HasPrefix(path, "/sync/") {
			s.triggerRelayPoll(userID)
		}
	}
}

// triggerRelayPoll runs the watcher for this user with a leading AND a
// trailing edge (shared with the nudge, see handleNudge): poll immediately on the first sync of a session (fast hooks
// for single-action syncs), then once more after the session goes quiet — a
// sync session is several requests over seconds, and polling only at its
// START races the batches that carry the actual changes (seen live
// 2026-07-31: a mark-played in a later batch was skipped for good).
func (s *Server) triggerRelayPoll(userID int64) {
	if s.progress == nil {
		return
	}
	const quiet = 6 * time.Second

	s.relayPollMu.Lock()
	if s.relayPollLast == nil {
		s.relayPollLast = map[int64]time.Time{}
	}
	if s.relayTriggerLast == nil {
		s.relayTriggerLast = map[int64]time.Time{}
	}
	if s.relayPollPending == nil {
		s.relayPollPending = map[int64]bool{}
	}
	now := time.Now()
	s.relayTriggerLast[userID] = now
	leading := now.Sub(s.relayPollLast[userID]) >= quiet
	if leading {
		s.relayPollLast[userID] = now
	}
	scheduleTrailing := !s.relayPollPending[userID]
	if scheduleTrailing {
		s.relayPollPending[userID] = true
	}
	s.relayPollMu.Unlock()

	if leading {
		go s.runRelayPoll(userID)
	}
	if scheduleTrailing {
		go func() {
			// Sleep until `quiet` after the LAST trigger, not a full `quiet`
			// per round — that could stretch to nearly twice the window.
			wait := quiet
			for {
				time.Sleep(wait)
				s.relayPollMu.Lock()
				quietFor := time.Since(s.relayTriggerLast[userID])
				if quietFor >= quiet {
					s.relayPollPending[userID] = false
					s.relayPollMu.Unlock()
					break
				}
				s.relayPollMu.Unlock()
				wait = quiet - quietFor
			}
			s.runRelayPoll(userID)
		}()
	}
}

func (s *Server) runRelayPoll(userID int64) {
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	if err := s.progress.PollUser(ctx, userID); err != nil {
		s.logger.Warn("relay-triggered poll", "user", userID, "err", err)
	}
}

// observeAppRecords hands the app's outgoing episode records to the watcher,
// which catches actions whose client stamps a poll would never return, and
// merges them into the replica in the same transaction.
func (s *Server) observeAppRecords(userID int64, episodes []pc.EpisodeProgress) {
	if len(episodes) == 0 {
		return
	}
	if s.progress != nil {
		err := s.progress.ObserveAppRecords(userID, episodes)
		if err == nil {
			return
		}
		s.logger.Warn("relay: app records", "err", err)
	}
	// No watcher, or its commit failed: the replica still gets the records.
	if err := s.store.UpsertReplicaEpisodes(userID, "relay-req", episodes); err != nil {
		s.logger.Warn("relay: replica episodes", "source", "relay-req", "err", err)
	}
}

func (s *Server) feedReplica(userID int64, source string, sync pc.ProgressSync) {
	if err := s.store.UpsertReplicaEpisodes(userID, source, sync.Episodes); err != nil {
		s.logger.Warn("relay: replica episodes", "source", source, "err", err)
	}
	if err := s.store.UpsertReplicaRecords(userID, source, sync.Others); err != nil {
		s.logger.Warn("relay: replica records", "source", source, "err", err)
	}
}
