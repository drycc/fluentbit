// drycc quickwit plugin
package main

import (
	"C"
)

import (
	"bytes"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"text/template"
	"time"
	"unsafe"

	"github.com/Masterminds/sprig/v3"
	"github.com/fluent/fluent-bit-go/output"
)

var (
	MaxLen    int64
	Revision  string
	BuildDate string

	// plugin config
	BaseURL        string
	IndexName      string
	Compress       bool
	BufferSize     int
	JSONDateKey    string
	JSONDateFormat string
	// internal variables
	BufferPool        sync.Pool
	IndexNameTemplate *template.Template
)

// newHTTPClient builds the shared client used by every flush. Keeping one
// client alive lets idle connections be reused across flushes.
func newHTTPClient(compress bool) *http.Client {
	return &http.Client{
		CheckRedirect: func(_ *http.Request, _ []*http.Request) error {
			return http.ErrUseLastResponse
		},
		Transport: &http.Transport{
			TLSClientConfig:    &tls.Config{InsecureSkipVerify: false},
			ForceAttemptHTTP2:  true,
			MaxIdleConns:       100,
			IdleConnTimeout:    90 * time.Second,
			DisableCompression: !compress,
		},
		Timeout: 30 * time.Second,
	}
}

// httpClient defaults to no compression; FLBPluginInit replaces it once the
// Compress option has been parsed.
var httpClient = newHTTPClient(false)

//export FLBPluginRegister
func FLBPluginRegister(ctx unsafe.Pointer) int {
	fmt.Printf("Quickwit output version %s %s", Revision, BuildDate)
	return output.FLBPluginRegister(ctx, "quickwit", "Ship fluent-bit logs to quickwit")
}

// (fluentbit will call this)
// ctx (context) pointer to fluentbit context (state/ c code)
//
//export FLBPluginInit
func FLBPluginInit(ctx unsafe.Pointer) int {
	BaseURL = output.FLBPluginConfigKey(ctx, "Base_URL")
	IndexName = output.FLBPluginConfigKey(ctx, "Index_Name")
	Compress, _ = strconv.ParseBool(output.FLBPluginConfigKey(ctx, "Compress"))

	var err error
	BufferSize, err = strconv.Atoi(output.FLBPluginConfigKey(ctx, "Buffer_Size"))
	if err != nil {
		panic(err)
	}
	BufferPool = sync.Pool{
		New: func() any {
			buffer := &bytes.Buffer{}
			buffer.Grow(BufferSize)
			return buffer
		},
	}
	IndexNameTemplate, err = template.New("index").Funcs(sprig.FuncMap()).Parse(IndexName)
	if err != nil {
		panic(err)
	}
	JSONDateKey = output.FLBPluginConfigKey(ctx, "Json_Date_Key")
	JSONDateFormat = output.FLBPluginConfigKey(ctx, "Json_Date_Format")
	httpClient = newHTTPClient(Compress)
	return output.FLB_OK
}

//export FLBPluginFlushCtx
//revive:disable:unused-parameter
func FLBPluginFlushCtx(ctx, data unsafe.Pointer, length C.int, _ *C.char) int {
	decoder := output.NewDecoder(data, int(length))
	results := make(map[string]*bytes.Buffer)
	for {
		ret, ts, rec := output.GetRecord(decoder)
		if ret != 0 {
			break
		}
		data := convertMap(rec)
		data[JSONDateKey] = formatTime(ts, JSONDateFormat)
		if jsonBytes, err := json.Marshal(data); err == nil {
			var buffer bytes.Buffer
			IndexNameTemplate.Execute(&buffer, data)
			index := buffer.String()
			if buffer, ok := results[index]; !ok {
				buffer := BufferPool.Get().(*bytes.Buffer)
				results[index] = buffer
				buffer.Write(jsonBytes)
				buffer.WriteByte('\n')
			} else {
				buffer.Write(jsonBytes)
				buffer.WriteByte('\n')
			}
		}
	}
	err := sendResults(results)
	releaseResults(results)
	if err != nil {
		if isRetryable(err) {
			fmt.Printf("quickwit: flush failed, requesting retry: %v\n", err)
			return output.FLB_RETRY
		}
		fmt.Printf("quickwit: flush failed permanently: %v\n", err)
		return output.FLB_ERROR
	}
	return output.FLB_OK
}

//export FLBPluginExit
func FLBPluginExit() int {
	return output.FLB_OK
}

func formatTime(ts any, format string) string {
	var timestamp time.Time
	switch t := ts.(type) {
	case output.FLBTime:
		timestamp = ts.(output.FLBTime).Time
	case uint64:
		timestamp = time.Unix(int64(t), 0)
	default:
		timestamp = time.Now()
	}
	switch format {
	case "rfc3399":
		return timestamp.Format(time.RFC3339)
	case "unix_timestamp":
		return fmt.Sprint(timestamp.Unix())
	default:
		return timestamp.Format(strings.NewReplacer(
			"%Y", "2006",
			"%y", "06",
			"%m", "01",
			"%d", "02",
			"%H", "15",
			"%I", "03",
			"%M", "04",
			"%S", "05",
			"%p", "PM",
			"%L", "000",
			"%f", "000000",
			"%z", "-0700",
			"%Z", "MST",
		).Replace(format))
	}
}

func convertMap(values map[any]any) map[string]any {
	m := make(map[string]any)
	for k, v := range values {
		key := fmt.Sprintf("%v", k)
		switch t := v.(type) {
		case []byte:
			m[key] = string(t)
		case map[any]any:
			m[key] = convertMap(t)
		default:
			m[key] = v
		}
	}
	return m
}

const (
	maxQuickwitResponseBodyBytes    = 64 * 1024
	maxQuickwitResponseMessageBytes = 4096
)

type ingestError struct {
	err       error
	retryable bool
}

func (e *ingestError) Error() string {
	return e.err.Error()
}

func (e *ingestError) Unwrap() error {
	return e.err
}

func isRetryable(err error) bool {
	var ingestErr *ingestError
	return errors.As(err, &ingestErr) && ingestErr.retryable
}

func sendResults(results map[string]*bytes.Buffer) error {
	var errs []error
	retryable := true
	for index, body := range results {
		url := fmt.Sprintf("%s/api/v1/%s/ingest", BaseURL, index)
		if err := sendRequest(url, body); err != nil {
			errs = append(errs, fmt.Errorf("index %q: %w", index, err))
			if !isRetryable(err) {
				retryable = false
			}
		}
	}
	if len(errs) == 0 {
		return nil
	}
	return &ingestError{err: errors.Join(errs...), retryable: retryable}
}

// sendRequest POSTs one NDJSON body to the Quickwit ingest endpoint and
// classifies whether fluent-bit can safely retry the batch.
func sendRequest(url string, body *bytes.Buffer) error {
	req, err := http.NewRequest(http.MethodPost, url, body)
	if err != nil {
		return &ingestError{err: fmt.Errorf("build request: %w", err), retryable: false}
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := httpClient.Do(req)
	if err != nil {
		return &ingestError{err: fmt.Errorf("send request: %w", err), retryable: true}
	}
	defer resp.Body.Close()
	responseBody, readErr := io.ReadAll(io.LimitReader(resp.Body, maxQuickwitResponseBodyBytes+1))
	if resp.StatusCode < 200 || resp.StatusCode > 299 {
		retryable := resp.StatusCode == http.StatusRequestTimeout ||
			resp.StatusCode == http.StatusTooManyRequests ||
			(resp.StatusCode >= 500 && resp.StatusCode <= 599)
		responseMessage := strings.TrimSpace(string(responseBody))
		if len(responseMessage) > maxQuickwitResponseMessageBytes {
			responseMessage = responseMessage[:maxQuickwitResponseMessageBytes]
		}
		return &ingestError{
			err:       fmt.Errorf("quickwit answered %s, response: %q", resp.Status, responseMessage),
			retryable: retryable,
		}
	}
	if readErr != nil {
		return &ingestError{err: fmt.Errorf("read quickwit response: %w", readErr), retryable: true}
	}
	if len(responseBody) > maxQuickwitResponseBodyBytes {
		return &ingestError{
			err:       fmt.Errorf("quickwit response exceeds %d bytes", maxQuickwitResponseBodyBytes),
			retryable: false,
		}
	}

	var ingestResponse struct {
		NumDocsForProcessing uint64 `json:"num_docs_for_processing"`
		NumIngestedDocs      uint64 `json:"num_ingested_docs"`
		NumRejectedDocs      uint64 `json:"num_rejected_docs"`
	}
	if err := json.Unmarshal(responseBody, &ingestResponse); err != nil {
		return &ingestError{err: fmt.Errorf("decode quickwit response: %w", err), retryable: false}
	}
	if ingestResponse.NumRejectedDocs > 0 {
		return &ingestError{
			err: fmt.Errorf(
				"quickwit ingest rejected documents: submitted=%d ingested=%d rejected=%d",
				ingestResponse.NumDocsForProcessing,
				ingestResponse.NumIngestedDocs,
				ingestResponse.NumRejectedDocs,
			),
			retryable: false,
		}
	}
	return nil
}

// releaseResults returns flush buffers to the pool. The chunk itself stays
// owned by fluent-bit: on failure it re-flushes the original records, so
// discarding the serialized copies is safe.
func releaseResults(results map[string]*bytes.Buffer) {
	for _, buffer := range results {
		buffer.Reset()
		BufferPool.Put(buffer)
	}
}

func main() {}
