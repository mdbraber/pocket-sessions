package pc

import (
	"context"
	"net/http"
	"net/http/httptest"
	"testing"
)

// An unchanged catalog is not parsed again: by a 304 when the server honours
// the validators, by the body hash when it does not.
func TestFetchCatalogIfChanged(t *testing.T) {
	body := `{"podcast":{"title":"Show","author":"A","episodes":[{"uuid":"e1","title":"One","url":"https://x/e1.mp3","published":"2026-01-02T03:04:05Z"}]}}`
	etag := `"v1"`
	honour := true
	var conditional int
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/podcast/full/p1" { // the redirect to the static document
			http.Redirect(w, r, "/static/p1.json", http.StatusFound)
			return
		}
		if r.Header.Get("If-None-Match") != "" {
			conditional++
		}
		if honour && etag != "" && r.Header.Get("If-None-Match") == etag {
			w.WriteHeader(http.StatusNotModified)
			return
		}
		if etag != "" {
			w.Header().Set("ETag", etag)
		}
		_, _ = w.Write([]byte(body))
	}))
	defer srv.Close()
	old := catalogURL
	catalogURL = func(uuid string) string { return srv.URL + "/podcast/full/" + uuid }
	defer func() { catalogURL = old }()
	ctx := context.Background()

	catalog, v1, changed, err := FetchCatalogIfChanged(ctx, "p1", CatalogValidators{})
	if err != nil || !changed || catalog.Title != "Show" || len(catalog.Episodes) != 1 || catalog.Episodes[0].Published.IsZero() {
		t.Fatalf("first fetch: %+v changed=%v err=%v", catalog, changed, err)
	}
	if v1.ETag != etag || v1.BodyHash == "" {
		t.Fatalf("validators = %+v", v1)
	}
	if plain, err := FetchCatalog(ctx, "p1"); err != nil || plain.Title != "Show" {
		t.Fatalf("FetchCatalog: %+v err=%v", plain, err)
	}

	// 304: nothing parsed, validators kept. The header survived the redirect.
	_, v2, changed, err := FetchCatalogIfChanged(ctx, "p1", v1)
	if err != nil || changed || v2 != v1 || conditional == 0 {
		t.Fatalf("304: changed=%v v=%+v conditional=%d err=%v", changed, v2, conditional, err)
	}

	// A server that ignores the validator: the hash still says "unchanged".
	honour = false
	_, v3, changed, err := FetchCatalogIfChanged(ctx, "p1", v1)
	if err != nil || changed || v3.BodyHash != v1.BodyHash {
		t.Fatalf("hash match: changed=%v err=%v", changed, err)
	}

	// New content: parsed, new validators.
	body = `{"podcast":{"title":"Show","episodes":[{"uuid":"e1"},{"uuid":"e2"}]}}`
	etag = `"v2"`
	honour = true
	catalog, v4, changed, err := FetchCatalogIfChanged(ctx, "p1", v1)
	if err != nil || !changed || len(catalog.Episodes) != 2 || v4.ETag != etag || v4.BodyHash == v1.BodyHash {
		t.Fatalf("changed: %+v v=%+v changed=%v err=%v", catalog, v4, changed, err)
	}

	// Validators without a hash (nothing fully processed yet) are not sent.
	conditional = 0
	if _, _, changed, _ := FetchCatalogIfChanged(ctx, "p1", CatalogValidators{ETag: etag}); !changed || conditional != 0 {
		t.Errorf("hashless validators: changed=%v conditional=%d", changed, conditional)
	}
	// A broken document is an error and keeps the previous validators.
	body, etag = `{"podcast":`, `"v3"`
	if _, v, _, err := FetchCatalogIfChanged(ctx, "p1", v4); err == nil || v != v4 {
		t.Errorf("broken document: v=%+v err=%v", v, err)
	}
}
