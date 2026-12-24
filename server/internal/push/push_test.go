package push

import (
	"sync"
	"testing"
	"time"

	"github.com/mdbraber/pocket-sessions-server/internal/store"
)

type flushRecorder struct {
	mu      sync.Mutex
	cursors []int64
	at      []time.Time
}

func (f *flushRecorder) flush(userID, cursor int64, devices []store.Device) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.cursors = append(f.cursors, cursor)
	f.at = append(f.at, time.Now())
}

func (f *flushRecorder) snapshot() []int64 {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]int64(nil), f.cursors...)
}

func waitFor(t *testing.T, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", what)
		}
		time.Sleep(5 * time.Millisecond)
	}
}

// The first change goes out at once; the ones that follow inside the window
// ride a single flush at its end, carrying the latest cursor.
func TestDebouncerLeadingEdgeThenCoalesce(t *testing.T) {
	rec := &flushRecorder{}
	d := newDebouncer(rec.flush)
	d.window = 400 * time.Millisecond

	start := time.Now()
	d.NotifyChanged(1, 10, nil)
	waitFor(t, "the leading push", func() bool { return len(rec.snapshot()) == 1 })
	if elapsed := time.Since(start); elapsed > 200*time.Millisecond {
		t.Errorf("leading push took %v — it waited for the window", elapsed)
	}

	d.NotifyChanged(1, 11, nil)
	d.NotifyChanged(1, 12, nil)
	d.NotifyChanged(1, 13, nil)
	if got := rec.snapshot(); len(got) != 1 {
		t.Fatalf("followers were not held for the window: %v", got)
	}
	waitFor(t, "the trailing push", func() bool { return len(rec.snapshot()) == 2 })
	if got := rec.snapshot(); got[0] != 10 || got[1] != 13 {
		t.Errorf("pushes = %v, want [10 13]", got)
	}
	rec.mu.Lock()
	gap := rec.at[1].Sub(rec.at[0])
	rec.mu.Unlock()
	if gap < 300*time.Millisecond {
		t.Errorf("trailing push came %v after the leading one, inside the window", gap)
	}

	// Nothing more arrives: no further push, and the window closes so the
	// next change is a leading edge again.
	waitFor(t, "the window to close", func() bool {
		d.mu.Lock()
		defer d.mu.Unlock()
		return len(d.pending) == 0
	})
	if got := rec.snapshot(); len(got) != 2 {
		t.Fatalf("extra push with nothing pending: %v", got)
	}
	start = time.Now()
	d.NotifyChanged(1, 20, nil)
	waitFor(t, "the next leading push", func() bool { return len(rec.snapshot()) == 3 })
	if time.Since(start) > 200*time.Millisecond {
		t.Error("a change after the window closed was not sent at once")
	}
}

// One user's window does not delay another user's first push.
func TestDebouncerPerUser(t *testing.T) {
	rec := &flushRecorder{}
	d := newDebouncer(rec.flush)
	d.window = time.Second
	d.NotifyChanged(1, 1, nil)
	d.NotifyChanged(2, 2, nil)
	waitFor(t, "both leading pushes", func() bool { return len(rec.snapshot()) == 2 })
}
