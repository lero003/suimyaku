package main

import (
	"context"
	"errors"
	"testing"
	"testing/synctest"
	"time"

	"github.com/anacrolix/torrent/tracker"
)

func TestPrivateTrackerRetryWindow(t *testing.T) {
	outage := errors.New("tracker unavailable")
	for _, tc := range []struct {
		name               string
		started, hasNext   bool
		failures, attempts int
		elapsed            time.Duration
		wantErr            error
	}{
		{"next initial candidate", false, true, 3, 3, 3 * time.Second, outage},
		{"only tracker recovers", false, false, 5, 6, 31 * time.Second, nil},
		{"periodic announce recovers", true, true, 6, 7, 63 * time.Second, nil},
		{"failed established tracker eventually yields", true, true, 7, 7, 63 * time.Second, outage},
	} {
		t.Run(tc.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				start := time.Now()
				attempts := 0
				_, err := retryPrivateAnnounce(t.Context(), tc.started, tc.hasNext, func() (tracker.AnnounceResponse, error) {
					attempts++
					if attempts <= tc.failures {
						return tracker.AnnounceResponse{}, outage
					}
					return tracker.AnnounceResponse{}, nil
				})
				if attempts != tc.attempts || time.Since(start) != tc.elapsed || !errors.Is(err, tc.wantErr) {
					t.Fatalf("attempts %d, elapsed %s, error %v", attempts, time.Since(start), err)
				}
			})
		})
	}
}

func TestPrivateTrackerBackoffCancellation(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithTimeout(t.Context(), 4*time.Second)
		defer cancel()
		start := time.Now()
		attempts := 0
		_, err := retryPrivateAnnounce(ctx, true, false, func() (tracker.AnnounceResponse, error) {
			attempts++
			return tracker.AnnounceResponse{}, errors.New("tracker unavailable")
		})
		if !errors.Is(err, context.DeadlineExceeded) || attempts != 3 || time.Since(start) != 4*time.Second {
			t.Fatalf("cancellation after %s: attempts %d, error %v", time.Since(start), attempts, err)
		}
	})
}
