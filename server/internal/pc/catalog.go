package pc

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"time"
)

// The sync endpoint /user/podcast/list returns only uuids + folder/sort state;
// names and episode lists live in PC's PUBLIC catalog (static CDN-cached JSON,
// no auth). One fetch serves both the title enrichment (cached in podcast_meta)
// and the new-episode watcher.
const catalogBase = "https://podcast-api.pocketcasts.com"

type CatalogEpisode struct {
	UUID      string
	Title     string
	URL       string // the enclosure — how a hook recognizes where an episode came from
	Published time.Time
}

type CatalogPodcast struct {
	Title    string
	Author   string
	Episodes []CatalogEpisode
}

// CatalogValidators identify the catalog document a caller last processed.
type CatalogValidators struct {
	ETag         string
	LastModified string
	BodyHash     string // sha256 of the document, hex
}

// Overridable for tests.
var catalogURL = func(uuid string) string { return catalogBase + "/podcast/full/" + uuid }

// A catalog is a few hundred KB of JSON; this is a guard, not a limit anyone
// should meet.
const catalogBodyCap = 64 << 20

// FetchCatalog resolves a podcast's public catalog document.
func FetchCatalog(ctx context.Context, uuid string) (CatalogPodcast, error) {
	catalog, _, _, err := FetchCatalogIfChanged(ctx, uuid, CatalogValidators{})
	return catalog, err
}

// FetchCatalogIfChanged fetches a catalog unless it is the document `prev`
// describes: the request is conditional (If-None-Match / If-Modified-Since),
// and a full response whose bytes hash the same is not parsed either — the
// second check covers a CDN that ignores the validators. changed=false means
// "nothing new since prev"; the returned validators are then the ones to keep.
func FetchCatalogIfChanged(ctx context.Context, uuid string, prev CatalogValidators) (CatalogPodcast, CatalogValidators, bool, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, catalogURL(uuid), nil)
	if err != nil {
		return CatalogPodcast{}, prev, false, err
	}
	req.Header.Set("User-Agent", "Pocket Casts")
	// Only ever sent together with a hash of the body they came with, so a
	// 304 always refers to a document that was processed in full.
	if prev.BodyHash != "" {
		if prev.ETag != "" {
			req.Header.Set("If-None-Match", prev.ETag)
		} else if prev.LastModified != "" {
			req.Header.Set("If-Modified-Since", prev.LastModified)
		}
	}

	client := &http.Client{Timeout: 20 * time.Second, Transport: Transport} // follows the redirect to the static JSON
	resp, err := client.Do(req)
	if err != nil {
		return CatalogPodcast{}, prev, false, err
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusNotModified && prev.BodyHash != "" {
		return CatalogPodcast{}, prev, false, nil
	}
	if resp.StatusCode != http.StatusOK {
		return CatalogPodcast{}, prev, false, fmt.Errorf("catalog %s: HTTP %d", uuid, resp.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, catalogBodyCap))
	if err != nil {
		return CatalogPodcast{}, prev, false, fmt.Errorf("catalog %s: %w", uuid, err)
	}
	sum := sha256.Sum256(body)
	next := CatalogValidators{
		ETag:         resp.Header.Get("ETag"),
		LastModified: resp.Header.Get("Last-Modified"),
		BodyHash:     hex.EncodeToString(sum[:]),
	}
	if next.BodyHash == prev.BodyHash {
		return CatalogPodcast{}, next, false, nil
	}
	var doc struct {
		Podcast struct {
			Title    string `json:"title"`
			Author   string `json:"author"`
			Episodes []struct {
				UUID      string `json:"uuid"`
				Title     string `json:"title"`
				URL       string `json:"url"`
				Published string `json:"published"`
			} `json:"episodes"`
		} `json:"podcast"`
	}
	if err := json.Unmarshal(body, &doc); err != nil {
		return CatalogPodcast{}, prev, false, fmt.Errorf("catalog %s: %w", uuid, err)
	}
	out := CatalogPodcast{Title: doc.Podcast.Title, Author: doc.Podcast.Author}
	for _, ep := range doc.Podcast.Episodes {
		published, _ := time.Parse(time.RFC3339, ep.Published)
		out.Episodes = append(out.Episodes, CatalogEpisode{UUID: ep.UUID, Title: ep.Title, URL: ep.URL, Published: published})
	}
	return out, next, true, nil
}
