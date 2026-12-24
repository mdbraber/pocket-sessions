package api

import (
	"net/http"
	"strconv"
	"sync"
	"time"
)

// Long-polling for GET /session/v1/changes. Without it a foregrounded device
// learns of another device's change from a silent push (best effort, and
// throttled by iOS) or its next periodic fetch. With ?wait=<seconds> the
// request stays open until something changes for the user, so the news
// arrives in about one round trip.
//
// The request is exactly the plain one plus two optional parameters:
//
//	wait=<seconds>  hold the request this long (capped) while there is nothing
//	                newer than `since`; absent or 0 answers at once, as before
//	nudge=<seq>     the nudge sequence the client last saw; a different current
//	                one counts as news. Absent: the one current on arrival.
//
// The response has the same shape either way; one that timed out is the
// ordinary "nothing new" answer.

// Overridable for tests.
var longPollMax = 30 * time.Second

// More waiting requests than this for one user answer at once instead: each
// holds a connection and a goroutine, and no real set of devices needs more.
const maxLongPollsPerUser = 8

// changeHub wakes a user's waiting requests. In memory only: a restart drops
// the connections, and the clients' next request is an ordinary fetch.
type changeHub struct {
	mu      sync.Mutex
	signals map[int64]chan struct{} // closed, and replaced, on every wake
	waiting map[int64]int
}

// enter registers a waiting request; false means the user has too many.
func (h *changeHub) enter(userID int64) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.waiting == nil {
		h.waiting = map[int64]int{}
	}
	if h.waiting[userID] >= maxLongPollsPerUser {
		return false
	}
	h.waiting[userID]++
	return true
}

func (h *changeHub) leave(userID int64) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.waiting[userID]--; h.waiting[userID] <= 0 {
		delete(h.waiting, userID)
	}
}

// signal returns the channel the next wake will close. Take it BEFORE
// reading the store: a change that lands in between then still wakes.
func (h *changeHub) signal(userID int64) <-chan struct{} {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.signals == nil {
		h.signals = map[int64]chan struct{}{}
	}
	ch, ok := h.signals[userID]
	if !ok {
		ch = make(chan struct{})
		h.signals[userID] = ch
	}
	return ch
}

// wake releases every request waiting on the user. Never blocks.
func (h *changeHub) wake(userID int64) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if ch, ok := h.signals[userID]; ok {
		close(ch)
		delete(h.signals, userID)
	}
}

func (s *Server) handleGetChanges(w http.ResponseWriter, r *http.Request, userID int64) {
	query := r.URL.Query()
	since, _ := strconv.ParseInt(query.Get("since"), 10, 64)
	waitSeconds, _ := strconv.ParseFloat(query.Get("wait"), 64)
	wait := min(time.Duration(waitSeconds*float64(time.Second)), longPollMax)
	if wait <= 0 || !s.changes.enter(userID) {
		changes, err := s.store.ChangesSince(userID, since)
		if err != nil {
			http.Error(w, "store failed", http.StatusInternalServerError)
			return
		}
		writeJSON(w, changes)
		return
	}
	defer s.changes.leave(userID)

	knownNudge, haveNudge := int64(0), false
	if v := query.Get("nudge"); v != "" {
		if seq, err := strconv.ParseInt(v, 10, 64); err == nil {
			knownNudge, haveNudge = seq, true
		}
	}
	timeout := time.NewTimer(wait)
	defer timeout.Stop()
	for {
		signal := s.changes.signal(userID)
		changes, err := s.store.ChangesSince(userID, since)
		if err != nil {
			http.Error(w, "store failed", http.StatusInternalServerError)
			return
		}
		nudge := int64(0)
		if changes.Nudge != nil {
			nudge = changes.Nudge.Seq
		}
		if !haveNudge {
			knownNudge, haveNudge = nudge, true
		}
		if changes.Cursor > since || nudge != knownNudge {
			writeJSON(w, changes)
			return
		}
		select {
		case <-signal:
		case <-timeout.C:
			writeJSON(w, changes)
			return
		case <-r.Context().Done():
			return
		}
	}
}
