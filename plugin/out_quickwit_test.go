package main

import (
	"bytes"
	"io"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/fluent/fluent-bit-go/output"
)

var fixedTime = time.Date(2026, 12, 7, 10, 30, 5, 0, time.UTC)

// TestSendResultsSucceedsAndForwardsBody pins the happy-path wire contract:
// one POST per index to /api/v1/<index>/ingest carrying the NDJSON body
// byte-for-byte. A refactor of the HTTP client must not change this.
func TestSendResultsSucceedsAndForwardsBody(t *testing.T) {
	var gotMethod, gotPath, gotBody string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotMethod = r.Method
		gotPath = r.URL.Path
		body, err := io.ReadAll(r.Body)
		if err != nil {
			t.Errorf("reading request body: %v", err)
		}
		gotBody = string(body)
		w.WriteHeader(http.StatusOK)
	}))
	defer srv.Close()
	BaseURL = srv.URL

	results := map[string]*bytes.Buffer{
		"logs-e2e-logs": bytes.NewBufferString(`{"namespace":"e2e-logs"}` + "\n" + `{"seq":1}` + "\n"),
	}

	if err := sendResults(results); err != nil {
		t.Fatalf("sendResults on a 200 server must return nil, got %v", err)
	}
	if gotMethod != http.MethodPost {
		t.Errorf("method = %q, want POST", gotMethod)
	}
	if gotPath != "/api/v1/logs-e2e-logs/ingest" {
		t.Errorf("path = %q, want /api/v1/logs-e2e-logs/ingest", gotPath)
	}
	wantBody := `{"namespace":"e2e-logs"}` + "\n" + `{"seq":1}` + "\n"
	if gotBody != wantBody {
		t.Errorf("body = %q, want %q", gotBody, wantBody)
	}
}

// TestSendResultsFailsOnServerErrorStatus reproduces the data-loss bug:
// a non-2xx answer from Quickwit must be reported as an error so that
// fluent-bit can retry the chunk instead of dropping it silently.
func TestSendResultsFailsOnServerErrorStatus(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, "boom", http.StatusInternalServerError)
	}))
	defer srv.Close()
	BaseURL = srv.URL

	results := map[string]*bytes.Buffer{
		"logs-default": bytes.NewBufferString(`{"a":1}` + "\n"),
	}

	if err := sendResults(results); err == nil {
		t.Fatal("sendResults must return an error when Quickwit answers 500; nil means the batch is silently dropped")
	}
}

// TestSendResultsFailsOnConnectionError covers transport failures: if the
// Quickwit endpoint is unreachable the flush must fail so the chunk is
// retried, not silently discarded.
func TestSendResultsFailsOnConnectionError(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {}))
	BaseURL = srv.URL
	srv.Close() // nothing is listening anymore

	results := map[string]*bytes.Buffer{
		"logs-default": bytes.NewBufferString(`{"a":1}` + "\n"),
	}

	if err := sendResults(results); err == nil {
		t.Fatal("sendResults must return an error when the connection fails; nil means the batch is silently dropped")
	}
}

// TestSendResultsFailsWhenAnyIndexFails: flushes span several indexes. A
// failure on one of them must surface as an error (at-least-once delivery,
// accepting duplicates on retry) instead of a nil that drops everything.
func TestSendResultsFailsWhenAnyIndexFails(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.HasPrefix(r.URL.Path, "/api/v1/logs-bad/") {
			http.Error(w, "boom", http.StatusInternalServerError)
			return
		}
		w.WriteHeader(http.StatusOK)
	}))
	defer srv.Close()
	BaseURL = srv.URL

	results := map[string]*bytes.Buffer{
		"logs-bad":  bytes.NewBufferString(`{"i":1}` + "\n"),
		"logs-good": bytes.NewBufferString(`{"i":2}` + "\n"),
	}

	if err := sendResults(results); err == nil {
		t.Fatal("sendResults must return an error when any index ingest fails; a partial failure must not be swallowed")
	}
}

// TestFormatTime pins the timestamp contract with Quickwit: the Json_Date_Format
// option maps the fluent-bit record timestamp onto the record's date field.
func TestFormatTime(t *testing.T) {
	cases := []struct {
		name   string
		ts     any
		format string
		want   string
	}{
		{"rfc3399 from flb time", output.FLBTime{Time: fixedTime}, "rfc3399", "2026-12-07T10:30:05Z"},
		{"unix_timestamp from flb time", output.FLBTime{Time: fixedTime}, "unix_timestamp", "1796639405"},
		{"unix_timestamp from epoch seconds", uint64(1796639405), "unix_timestamp", "1796639405"},
		{"strftime tokens", output.FLBTime{Time: fixedTime}, "%Y-%m-%d %H:%M:%S", "2026-12-07 10:30:05"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			if got := formatTime(c.ts, c.format); got != c.want {
				t.Errorf("formatTime(%v, %q) = %q, want %q", c.ts, c.format, got, c.want)
			}
		})
	}
}

// TestConvertMap pins the record conversion: msgpack maps keyed by any
// become JSON-friendly string-keyed maps, byte slices become strings, and
// nested maps convert recursively.
func TestConvertMap(t *testing.T) {
	input := map[any]any{
		"str":    "value",
		"bytes":  []byte("raw"),
		"nested": map[any]any{"inner": 1},
		42:       "int-key",
	}
	want := map[string]any{
		"str":    "value",
		"bytes":  "raw",
		"nested": map[string]any{"inner": 1},
		"42":     "int-key",
	}
	if got := convertMap(input); !reflect.DeepEqual(got, want) {
		t.Errorf("convertMap() = %#v, want %#v", got, want)
	}
}
