package main

import (
	"bytes"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"testing"
	"text/template"
	"time"
	"unsafe"

	"github.com/fluent/fluent-bit-go/output"
)

var fixedTime = time.Date(2026, 12, 7, 10, 30, 5, 0, time.UTC)

// testMessagePackRecord is the 29-byte Fluent Bit record fixture from the
// fluent-bit-go decoder tests. It contains one timestamp and two log fields.
const testMessagePackRecordLength = 29

var testMessagePackRecord = [testMessagePackRecordLength]byte{
	0x92,
	0xd7, 0x00, 0x5e, 0xa9, 0x17, 0xe0, 0x00, 0x00, 0x00, 0x00,
	0x82,
	0xa7, 0x63, 0x6f, 0x6d, 0x70, 0x61, 0x63, 0x74,
	0xc3,
	0xa6, 0x73, 0x63, 0x68, 0x65, 0x6d, 0x61,
	0x01,
}

func flushTestRecordTo(t *testing.T, baseURL string) int {
	t.Helper()
	previousBaseURL := BaseURL
	previousIndexNameTemplate := IndexNameTemplate
	previousJSONDateKey := JSONDateKey
	previousJSONDateFormat := JSONDateFormat
	t.Cleanup(func() {
		BaseURL = previousBaseURL
		IndexNameTemplate = previousIndexNameTemplate
		JSONDateKey = previousJSONDateKey
		JSONDateFormat = previousJSONDateFormat
	})

	BaseURL = baseURL
	BufferPool.New = func() any { return &bytes.Buffer{} }
	IndexNameTemplate = template.Must(template.New("index").Parse("logs-drycc"))
	JSONDateKey = "timestamp"
	JSONDateFormat = "rfc3399"

	return FLBPluginFlushCtx(
		nil,
		unsafe.Pointer(&testMessagePackRecord[0]),
		testMessagePackRecordLength,
		nil,
	)
}

func flushTestRecord(t *testing.T, status int, responseBody string) int {
	t.Helper()
	requestCount := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requestCount++
		if r.URL.Path != "/api/v1/logs-drycc/ingest" {
			t.Errorf("request path = %q, want /api/v1/logs-drycc/ingest", r.URL.Path)
		}
		w.WriteHeader(status)
		if _, err := io.WriteString(w, responseBody); err != nil {
			t.Errorf("writing response: %v", err)
		}
	}))
	defer srv.Close()

	got := flushTestRecordTo(t, srv.URL)
	if requestCount != 1 {
		t.Errorf("request count = %d, want 1", requestCount)
	}
	return got
}

func TestFLBPluginFlushCtxTransientFailureRequestsRetry(t *testing.T) {
	if got := flushTestRecord(t, http.StatusInternalServerError, `{}`); got != output.FLB_RETRY {
		t.Errorf("FLBPluginFlushCtx() = %d, want FLB_RETRY (%d)", got, output.FLB_RETRY)
	}
}

func TestFLBPluginFlushCtxTransportFailureRequestsRetry(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {}))
	baseURL := srv.URL
	srv.Close()

	if got := flushTestRecordTo(t, baseURL); got != output.FLB_RETRY {
		t.Errorf("FLBPluginFlushCtx() = %d, want FLB_RETRY (%d)", got, output.FLB_RETRY)
	}
}

func TestFLBPluginFlushCtxPermanentHTTPErrorIsTerminal(t *testing.T) {
	if got := flushTestRecord(t, http.StatusBadRequest, `{}`); got != output.FLB_ERROR {
		t.Errorf("FLBPluginFlushCtx() = %d, want FLB_ERROR (%d)", got, output.FLB_ERROR)
	}
}

func TestFLBPluginFlushCtxRedirectLoopIsTerminal(t *testing.T) {
	requestCount := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requestCount++
		if r.URL.Path != "/api/v1/logs-drycc/ingest" {
			t.Errorf("request path = %q, want /api/v1/logs-drycc/ingest", r.URL.Path)
		}
		w.Header().Set("Location", r.URL.RequestURI())
		w.WriteHeader(http.StatusFound)
	}))
	defer srv.Close()

	if got := flushTestRecordTo(t, srv.URL); got != output.FLB_ERROR {
		t.Errorf("FLBPluginFlushCtx() = %d, want FLB_ERROR (%d)", got, output.FLB_ERROR)
	}
	if requestCount != 1 {
		t.Errorf("request count = %d, want 1; redirect responses must not be followed", requestCount)
	}
}

func TestFLBPluginFlushCtxRejectedDocumentsAreTerminal(t *testing.T) {
	responseBody := `{"num_docs_for_processing":1,"num_ingested_docs":0,"num_rejected_docs":1}`
	if got := flushTestRecord(t, http.StatusOK, responseBody); got != output.FLB_ERROR {
		t.Errorf("FLBPluginFlushCtx() = %d, want FLB_ERROR (%d)", got, output.FLB_ERROR)
	}
}

func TestFLBPluginFlushCtxAcceptedResponseSucceeds(t *testing.T) {
	if got := flushTestRecord(t, http.StatusOK, `{}`); got != output.FLB_OK {
		t.Errorf("FLBPluginFlushCtx() = %d, want FLB_OK (%d)", got, output.FLB_OK)
	}
}

func requireClassifiedIngestError(t *testing.T, err error) *ingestError {
	t.Helper()
	if err == nil {
		t.Fatal("expected an ingest error, got nil")
	}
	var classified *ingestError
	if !errors.As(err, &classified) {
		t.Fatalf("error %T is not a classified ingest error: %v", err, err)
	}
	return classified
}

func TestSendResultsPermanentFailureDominatesRetry(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/v1/logs-retryable/ingest":
			http.Error(w, "transient", http.StatusInternalServerError)
		case "/api/v1/logs-permanent/ingest":
			http.Error(w, "permanent", http.StatusBadRequest)
		default:
			t.Errorf("unexpected request path %q", r.URL.Path)
			http.Error(w, "unexpected", http.StatusInternalServerError)
		}
	}))
	defer srv.Close()
	BaseURL = srv.URL

	results := map[string]*bytes.Buffer{
		"logs-retryable": bytes.NewBufferString(`{"i":1}` + "\n"),
		"logs-permanent": bytes.NewBufferString(`{"i":2}` + "\n"),
	}
	err := sendResults(results)
	classified := requireClassifiedIngestError(t, err)
	if classified.retryable {
		t.Error("mixed transient and permanent failures must be non-retryable")
	}
	for _, want := range []string{
		`index "logs-retryable"`,
		"500 Internal Server Error",
		`response: "transient"`,
		`index "logs-permanent"`,
		"400 Bad Request",
		`response: "permanent"`,
	} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("joined error %q does not contain %q", err, want)
		}
	}
}

func sendRequestWithResponse(t *testing.T, status int, responseBody string) error {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(status)
		if _, err := io.WriteString(w, responseBody); err != nil {
			t.Errorf("writing response: %v", err)
		}
	}))
	defer srv.Close()
	return sendRequest(srv.URL, bytes.NewBufferString("{}\n"))
}

func TestSendRequestHTTPStatusRetryClassification(t *testing.T) {
	tests := []struct {
		name      string
		status    int
		retryable bool
	}{
		{name: "request timeout", status: http.StatusRequestTimeout, retryable: true},
		{name: "too many requests", status: http.StatusTooManyRequests, retryable: true},
		{name: "server error", status: http.StatusInternalServerError, retryable: true},
		{name: "service unavailable", status: http.StatusServiceUnavailable, retryable: true},
		{name: "bad request", status: http.StatusBadRequest, retryable: false},
		{name: "redirect", status: http.StatusFound, retryable: false},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			err := sendRequestWithResponse(t, test.status, `{}`)
			classified := requireClassifiedIngestError(t, err)
			if classified.retryable != test.retryable {
				t.Errorf("retryable = %t, want %t for HTTP %d", classified.retryable, test.retryable, test.status)
			}
		})
	}
}

func TestSendRequestHTTPErrorIncludesBoundedResponseMessage(t *testing.T) {
	t.Run("HTTP 400 trims and escapes the response message", func(t *testing.T) {
		err := sendRequestWithResponse(t, http.StatusBadRequest, " \tbad \"request\"\n\t ")
		want := `quickwit answered 400 Bad Request, response: "bad \"request\""`
		if err == nil || err.Error() != want {
			t.Fatalf("error = %v, want %q", err, want)
		}
	})

	t.Run("response message is capped at 4096 bytes", func(t *testing.T) {
		responseBody := "  " + strings.Repeat("x", 5000) + "\n"
		err := sendRequestWithResponse(t, http.StatusBadRequest, responseBody)
		requireClassifiedIngestError(t, err)
		want := `response: "` + strings.Repeat("x", 4096) + `"`
		if !strings.Contains(err.Error(), want) {
			t.Errorf("error does not contain the 4096-byte response message")
		}
		if strings.Contains(err.Error(), strings.Repeat("x", 4097)) {
			t.Errorf("error includes more than 4096 response-body bytes")
		}
	})
}

func TestSendRequestResponseContract(t *testing.T) {
	t.Run("rejected documents include counts and are terminal", func(t *testing.T) {
		responseBody := `{"num_docs_for_processing":12,"num_ingested_docs":9,"num_rejected_docs":3}`
		err := sendRequestWithResponse(t, http.StatusOK, responseBody)
		classified := requireClassifiedIngestError(t, err)
		if classified.retryable {
			t.Error("rejected documents must be non-retryable")
		}
		for _, want := range []string{"submitted=12", "ingested=9", "rejected=3"} {
			if !strings.Contains(err.Error(), want) {
				t.Errorf("error %q does not contain %q", err, want)
			}
		}
	})

	t.Run("malformed success response is terminal", func(t *testing.T) {
		err := sendRequestWithResponse(t, http.StatusOK, `{not-json`)
		classified := requireClassifiedIngestError(t, err)
		if classified.retryable {
			t.Error("malformed 2xx JSON must be non-retryable")
		}
	})

	t.Run("valid JSON prefix beyond the response limit is terminal", func(t *testing.T) {
		responseBody := `{}` + strings.Repeat(" ", maxQuickwitResponseBodyBytes-1)
		err := sendRequestWithResponse(t, http.StatusOK, responseBody)
		classified := requireClassifiedIngestError(t, err)
		if classified.retryable {
			t.Error("oversized 2xx responses must be non-retryable")
		}
		if !strings.Contains(err.Error(), "quickwit response exceeds 65536 bytes") {
			t.Errorf("error %q does not identify the oversized response", err)
		}
	})
}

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
		if _, err := io.WriteString(w, `{}`); err != nil {
			t.Errorf("writing response: %v", err)
		}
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
		if _, err := io.WriteString(w, `{}`); err != nil {
			t.Errorf("writing response: %v", err)
		}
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
