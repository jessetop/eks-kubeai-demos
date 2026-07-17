// ttft-observer: reverse-proxy sidecar that measures per-request Time-To-First-Token
// by watching the SSE stream from an OpenAI-compatible server (llama-server) and
// exposing the results as same-origin JSON at /stats. No metrics pipeline involved.
//
// Endpoints (listens on :8080):
//   /v1/*     -> proxied to UPSTREAM (default http://127.0.0.1:8000); streaming
//                chat completions are observed in flight, everything else passes through.
//   /stats    -> JSON snapshot of the last 50 completed streaming requests.
//   /healthz  -> 200 iff upstream /health answered 200 within the last 5 s.
package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"io"
	"log"
	"net/http"
	"net/http/httputil"
	"net/url"
	"os"
	"strings"
	"sync"
	"time"
)

const (
	listenAddr      = ":8080"
	ringSize        = 50
	healthInterval  = 2 * time.Second
	healthFreshness = 5 * time.Second
)

// observation is one completed streaming chat request.
type observation struct {
	TTFTSeconds     float64 `json:"ttft_seconds"`
	TokensPerSecond float64 `json:"tokens_per_second"`
	Tokens          int     `json:"tokens"`
	Artifact        bool    `json:"artifact"` // true iff ttft <= 0 (AC 10.6)
	CompletedAt     string  `json:"completed_at"`
}

// statsStore is a mutex-guarded ring buffer of the last ringSize observations
// plus running totals.
type statsStore struct {
	mu       sync.Mutex
	recent   []observation // newest last
	requests int64
	tokens   int64
}

func (s *statsStore) add(o observation) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.recent = append(s.recent, o)
	if len(s.recent) > ringSize {
		s.recent = s.recent[len(s.recent)-ringSize:]
	}
	s.requests++
	s.tokens += int64(o.Tokens)
}

func (s *statsStore) snapshot() ([]byte, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	var last *observation
	if n := len(s.recent); n > 0 {
		o := s.recent[n-1]
		last = &o
	}
	recent := s.recent
	if recent == nil {
		recent = []observation{}
	}
	return json.Marshal(map[string]any{
		"last": last,
		"totals": map[string]int64{
			"requests": s.requests,
			"tokens":   s.tokens,
		},
		"recent": recent,
	})
}

// upstreamHealth tracks the last time the upstream /health returned 200.
type upstreamHealth struct {
	mu     sync.Mutex
	lastOK time.Time
}

func (h *upstreamHealth) markOK() {
	h.mu.Lock()
	h.lastOK = time.Now()
	h.mu.Unlock()
}

func (h *upstreamHealth) healthy() bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	return !h.lastOK.IsZero() && time.Since(h.lastOK) <= healthFreshness
}

func (h *upstreamHealth) watch(base string) {
	client := &http.Client{Timeout: healthInterval}
	for {
		resp, err := client.Get(base + "/health")
		if err == nil {
			if resp.StatusCode == http.StatusOK {
				h.markOK()
			}
			resp.Body.Close()
		}
		time.Sleep(healthInterval)
	}
}

// sseChunk is the subset of an OpenAI-compatible streaming frame we care about.
type sseChunk struct {
	Choices []struct {
		Delta struct {
			Content *string `json:"content"`
		} `json:"delta"`
	} `json:"choices"`
}

func main() {
	upstream := os.Getenv("UPSTREAM")
	if upstream == "" {
		upstream = "http://127.0.0.1:8000"
	}
	upstreamURL, err := url.Parse(upstream)
	if err != nil {
		log.Fatalf("invalid UPSTREAM %q: %v", upstream, err)
	}

	stats := &statsStore{}
	health := &upstreamHealth{}
	go health.watch(strings.TrimSuffix(upstream, "/"))

	// Pass-through proxy for everything we do not observe. FlushInterval -1
	// flushes after every write so SSE passes through in real time.
	proxy := &httputil.ReverseProxy{
		Rewrite: func(pr *httputil.ProxyRequest) {
			pr.SetURL(upstreamURL)
			pr.SetXForwarded()
		},
		FlushInterval: -1,
		ErrorHandler: func(w http.ResponseWriter, r *http.Request, err error) {
			log.Printf("proxy error: %s %s: %v", r.Method, r.URL.Path, err)
			http.Error(w, "upstream unavailable", http.StatusBadGateway)
		},
	}

	// No timeout: streaming responses can run for minutes; the request
	// context cancels the exchange if the client goes away.
	streamClient := &http.Client{}

	mux := http.NewServeMux()

	mux.HandleFunc("GET /stats", func(w http.ResponseWriter, r *http.Request) {
		body, err := stats.snapshot()
		if err != nil {
			http.Error(w, "stats marshal error", http.StatusInternalServerError)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Cache-Control", "no-store")
		w.Write(body)
	})

	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		if health.healthy() {
			w.WriteHeader(http.StatusOK)
			io.WriteString(w, "ok\n")
			return
		}
		w.WriteHeader(http.StatusServiceUnavailable)
		io.WriteString(w, "upstream unhealthy\n")
	})

	mux.HandleFunc("/v1/", func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPost && r.URL.Path == "/v1/chat/completions" {
			body, err := io.ReadAll(r.Body)
			r.Body.Close()
			if err != nil {
				http.Error(w, "failed to read request body", http.StatusBadRequest)
				return
			}
			var probe struct {
				Stream bool `json:"stream"`
			}
			if json.Unmarshal(body, &probe) == nil && probe.Stream {
				observeStream(w, r, upstream, body, streamClient, stats)
				return
			}
			// Non-streaming chat: restore the body and pass through.
			r.Body = io.NopCloser(bytes.NewReader(body))
			r.ContentLength = int64(len(body))
		}
		proxy.ServeHTTP(w, r)
	})

	log.Printf("ttft-observer listening on %s, upstream %s", listenAddr, upstream)
	log.Fatal(http.ListenAndServe(listenAddr, mux))
}

// observeStream forwards a streaming chat completion to the upstream, relays
// the SSE response to the client unmodified (flushing per line), and records
// TTFT / tokens-per-second when the stream ends.
func observeStream(w http.ResponseWriter, r *http.Request, upstream string, body []byte, client *http.Client, stats *statsStore) {
	tStart := time.Now() // request body fully read

	req, err := http.NewRequestWithContext(r.Context(), http.MethodPost,
		strings.TrimSuffix(upstream, "/")+r.URL.RequestURI(), bytes.NewReader(body))
	if err != nil {
		http.Error(w, "bad upstream request", http.StatusInternalServerError)
		return
	}
	req.Header = r.Header.Clone()
	req.Header.Del("Connection")
	// Let the transport negotiate encoding so it transparently decompresses;
	// the SSE line scanner below must see plaintext frames.
	req.Header.Del("Accept-Encoding")
	req.ContentLength = int64(len(body))

	resp, err := client.Do(req)
	if err != nil {
		http.Error(w, "upstream unavailable", http.StatusBadGateway)
		return
	}
	defer resp.Body.Close()

	for k, vv := range resp.Header {
		for _, v := range vv {
			w.Header().Add(k, v)
		}
	}
	w.WriteHeader(resp.StatusCode)
	flusher, canFlush := w.(http.Flusher)

	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		// Error body (JSON, not SSE): relay without observing.
		io.Copy(w, resp.Body)
		return
	}

	var (
		tokens      int
		tFirstToken time.Time
	)
	reader := bufio.NewReader(resp.Body)
	for {
		line, readErr := reader.ReadBytes('\n')
		if len(line) > 0 {
			if _, werr := w.Write(line); werr != nil {
				break // client went away; stop relaying
			}
			if canFlush {
				flusher.Flush() // critical: tokens must reach the browser in real time
			}
			if payload, ok := ssePayload(line); ok && hasContent(payload) {
				tokens++
				if tokens == 1 {
					tFirstToken = time.Now()
				}
			}
		}
		if readErr != nil {
			break // io.EOF ends the stream; other errors also end it
		}
	}
	tEnd := time.Now()

	var ttft, tps float64
	if tokens > 0 {
		ttft = tFirstToken.Sub(tStart).Seconds()
		if gen := tEnd.Sub(tFirstToken).Seconds(); tokens > 1 && gen > 0 {
			tps = float64(tokens-1) / gen
		}
	}
	stats.add(observation{
		TTFTSeconds:     ttft,
		TokensPerSecond: tps,
		Tokens:          tokens,
		Artifact:        ttft <= 0,
		CompletedAt:     tEnd.UTC().Format(time.RFC3339),
	})
}

// ssePayload extracts the payload of a `data:` SSE line, reporting false for
// other lines and for the [DONE] sentinel.
func ssePayload(line []byte) ([]byte, bool) {
	trimmed := bytes.TrimSpace(line)
	if !bytes.HasPrefix(trimmed, []byte("data:")) {
		return nil, false
	}
	payload := bytes.TrimSpace(trimmed[len("data:"):])
	if len(payload) == 0 || bytes.Equal(payload, []byte("[DONE]")) {
		return nil, false
	}
	return payload, true
}

// hasContent reports whether an SSE frame carries a non-empty
// choices[0].delta.content string (role-delimiter frames carry none).
func hasContent(payload []byte) bool {
	var chunk sseChunk
	if err := json.Unmarshal(payload, &chunk); err != nil {
		return false
	}
	return len(chunk.Choices) > 0 &&
		chunk.Choices[0].Delta.Content != nil &&
		*chunk.Choices[0].Delta.Content != ""
}
