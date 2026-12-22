package resourcewatcher

import (
	"context"
	"errors"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/rooty0/kubectl-fzf/v3/internal/k8s/resources"
	"github.com/rooty0/kubectl-fzf/v3/internal/k8s/store/storetest"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes/scheme"
	"k8s.io/client-go/rest/fake"
)

// The ListWatch produced by getCacheListWatch must pin ResourceVersion="0"
// on LISTs only. On WATCHes it has to leave the resourceVersion filled in by
// the reflector untouched, otherwise every re-watch loses its resume point.
func TestGetCacheListWatchResourceVersion(t *testing.T) {
	var mu sync.Mutex
	var queries []url.Values
	restClient := &fake.RESTClient{
		NegotiatedSerializer: scheme.Codecs.WithoutConversion(),
		GroupVersion:         corev1.SchemeGroupVersion,
		VersionedAPIPath:     "/api/v1",
		Client: fake.CreateHTTPClient(func(req *http.Request) (*http.Response, error) {
			mu.Lock()
			queries = append(queries, req.URL.Query())
			mu.Unlock()
			return &http.Response{
				StatusCode: http.StatusOK,
				Header:     http.Header{"Content-Type": []string{"application/json"}},
				Body: io.NopCloser(strings.NewReader(
					`{"kind":"PodList","apiVersion":"v1","metadata":{"resourceVersion":"99"},"items":[]}`)),
			}, nil
		}),
	}

	watcher := &ResourceWatcher{}
	lw := watcher.getCacheListWatch(WatchConfig{
		resourceType: resources.ResourceTypePod,
		getter:       restClient,
	}, "")

	_, err := lw.ListWithContext(context.Background(), metav1.ListOptions{})
	require.NoError(t, err)

	// Decoding a PodList as a watch stream is expected to fail; what matters
	// is the request sent on the wire.
	w, _ := lw.WatchWithContext(context.Background(), metav1.ListOptions{ResourceVersion: "12345"})
	if w != nil {
		w.Stop()
	}

	mu.Lock()
	defer mu.Unlock()
	require.Len(t, queries, 2)
	assert.Equal(t, "0", queries[0].Get("resourceVersion"))
	assert.Empty(t, queries[0].Get("watch"))
	assert.Equal(t, "12345", queries[1].Get("resourceVersion"))
	assert.Equal(t, "true", queries[1].Get("watch"))
}

func podListRESTClient(handler func(*http.Request) (*http.Response, error)) *fake.RESTClient {
	return &fake.RESTClient{
		NegotiatedSerializer: scheme.Codecs.WithoutConversion(),
		GroupVersion:         corev1.SchemeGroupVersion,
		VersionedAPIPath:     "/api/v1",
		Client:               fake.CreateHTTPClient(handler),
	}
}

func podCacheBytes(t *testing.T, cacheRoot string) []byte {
	t.Helper()
	contents, err := os.ReadFile(filepath.Join(cacheRoot, "test", "pods"))
	require.NoError(t, err)
	return contents
}

func TestDoPollFailurePreservesState(t *testing.T) {
	testCases := []struct {
		name    string
		handler func(*http.Request) (*http.Response, error)
	}{
		{
			name: "cluster is unreachable",
			handler: func(*http.Request) (*http.Response, error) {
				return nil, errors.New("offline")
			},
		},
		{
			name: "response cannot be decoded",
			handler: func(*http.Request) (*http.Response, error) {
				return &http.Response{
					StatusCode: http.StatusOK,
					Header:     http.Header{"Content-Type": []string{"application/json"}},
					Body:       io.NopCloser(strings.NewReader(`not-json`)),
				}, nil
			},
		},
		{
			name: "response is not a list",
			handler: func(*http.Request) (*http.Response, error) {
				return &http.Response{
					StatusCode: http.StatusOK,
					Header:     http.Header{"Content-Type": []string{"application/json"}},
					Body: io.NopCloser(strings.NewReader(
						`{"kind":"Pod","apiVersion":"v1","metadata":{"name":"one"}}`)),
				}, nil
			},
		},
	}
	for _, testCase := range testCases {
		t.Run(testCase.name, func(t *testing.T) {
			cacheRoot, resourceStore := storetest.GetTestPodStore(t)
			require.NoError(t, resourceStore.DumpFullState())
			before := podCacheBytes(t, cacheRoot)
			beforeStats := resourceStore.GetStats().ItemPerNamespace
			lastDumped := resourceStore.GetStats().LastDumped

			watcher := &ResourceWatcher{}
			listWatch := watcher.getCacheListWatch(WatchConfig{
				resourceType: resources.ResourceTypePod,
				getter:       podListRESTClient(testCase.handler),
			}, "")
			err := watcher.doPoll(context.Background(), listWatch, resourceStore)
			require.Error(t, err)
			time.Sleep(600 * time.Millisecond)
			require.NoError(t, resourceStore.DumpFullState())

			assert.Equal(t, before, podCacheBytes(t, cacheRoot))
			assert.Equal(t, beforeStats, resourceStore.GetStats().ItemPerNamespace)
			assert.Equal(t, lastDumped, resourceStore.GetStats().LastDumped)
		})
	}
}

func TestDoPollSuccessReplacesState(t *testing.T) {
	cacheRoot, resourceStore := storetest.GetTestPodStore(t)
	require.NoError(t, resourceStore.DumpFullState())
	before := podCacheBytes(t, cacheRoot)

	watcher := &ResourceWatcher{}
	listWatch := watcher.getCacheListWatch(WatchConfig{
		resourceType: resources.ResourceTypePod,
		getter: podListRESTClient(func(*http.Request) (*http.Response, error) {
			return &http.Response{
				StatusCode: http.StatusOK,
				Header:     http.Header{"Content-Type": []string{"application/json"}},
				Body: io.NopCloser(strings.NewReader(
					`{"kind":"PodList","apiVersion":"v1","metadata":{},"items":[{"kind":"Pod","apiVersion":"v1","metadata":{"name":"one","namespace":"default"}}]}`)),
			}, nil
		}),
	}, "")
	require.NoError(t, watcher.doPoll(context.Background(), listWatch, resourceStore))
	time.Sleep(600 * time.Millisecond)
	require.NoError(t, resourceStore.DumpFullState())

	assert.NotEqual(t, before, podCacheBytes(t, cacheRoot))
	assert.Equal(t, map[string]int{"default": 1}, resourceStore.GetStats().ItemPerNamespace)
}

func TestNextPollDelay(t *testing.T) {
	offline := errors.New("offline")
	testCases := []struct {
		name          string
		pollingPeriod time.Duration
		retryDelay    time.Duration
		pollErr       error
		wantWait      time.Duration
		wantRetry     time.Duration
	}{
		{name: "success uses normal period", pollingPeriod: 10 * time.Minute, retryDelay: 20 * time.Second, wantWait: 10 * time.Minute, wantRetry: 5 * time.Second},
		{name: "first failure waits five seconds", pollingPeriod: 10 * time.Minute, retryDelay: 5 * time.Second, pollErr: offline, wantWait: 5 * time.Second, wantRetry: 10 * time.Second},
		{name: "second failure doubles delay", pollingPeriod: 10 * time.Minute, retryDelay: 10 * time.Second, pollErr: offline, wantWait: 10 * time.Second, wantRetry: 20 * time.Second},
		{name: "near cap", pollingPeriod: 10 * time.Minute, retryDelay: 5 * time.Minute, pollErr: offline, wantWait: 5 * time.Minute, wantRetry: 10 * time.Minute},
		{name: "failure stays at cap", pollingPeriod: 10 * time.Minute, retryDelay: 10 * time.Minute, pollErr: offline, wantWait: 10 * time.Minute, wantRetry: 10 * time.Minute},
		{name: "short period bounds delay", pollingPeriod: 2 * time.Second, retryDelay: 5 * time.Second, pollErr: offline, wantWait: 2 * time.Second, wantRetry: 2 * time.Second},
		{name: "success resets retry delay", pollingPeriod: 10 * time.Minute, retryDelay: 10 * time.Minute, wantWait: 10 * time.Minute, wantRetry: 5 * time.Second},
	}
	for _, testCase := range testCases {
		t.Run(testCase.name, func(t *testing.T) {
			wait, nextRetry := nextPollDelay(testCase.pollingPeriod, 5*time.Second, testCase.retryDelay, testCase.pollErr)
			assert.Equal(t, testCase.wantWait, wait)
			assert.Equal(t, testCase.wantRetry, nextRetry)
		})
	}
}

func TestPollResourceDefaultAttemptDeadline(t *testing.T) {
	_, resourceStore := storetest.GetTestPodStore(t)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	var remaining time.Duration
	restClient := podListRESTClient(func(req *http.Request) (*http.Response, error) {
		deadline, ok := req.Context().Deadline()
		require.True(t, ok)
		remaining = time.Until(deadline)
		cancel()
		return nil, errors.New("stop")
	})
	watcher := &ResourceWatcher{}
	watcher.pollResource(ctx, WatchConfig{
		resourceType:  resources.ResourceTypePod,
		getter:        restClient,
		pollingPeriod: time.Millisecond,
	}, resourceStore)

	assert.Greater(t, remaining, 25*time.Second)
	assert.LessOrEqual(t, remaining, defaultPollAttemptTimeout)
}

func TestPollResourceAttemptTimeoutAndCancellation(t *testing.T) {
	_, resourceStore := storetest.GetTestPodStore(t)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	var attemptErr error
	restClient := podListRESTClient(func(req *http.Request) (*http.Response, error) {
		<-req.Context().Done()
		attemptErr = req.Context().Err()
		cancel()
		return nil, attemptErr
	})
	watcher := &ResourceWatcher{pollRequestTimeout: 20 * time.Millisecond}
	start := time.Now()
	done := make(chan struct{})
	go func() {
		watcher.pollResource(ctx, WatchConfig{
			resourceType:  resources.ResourceTypePod,
			getter:        restClient,
			pollingPeriod: time.Hour,
		}, resourceStore)
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("poller did not stop after attempt timeout")
	}

	require.ErrorIs(t, attemptErr, context.DeadlineExceeded)
	assert.Less(t, time.Since(start), time.Second)
}

func TestPollResourceRetriesAfterFailureThenRecovers(t *testing.T) {
	_, resourceStore := storetest.GetTestPodStore(t)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	attempted := make(chan int, 2)
	attempt := 0
	restClient := podListRESTClient(func(*http.Request) (*http.Response, error) {
		attempt++
		attempted <- attempt
		if attempt == 1 {
			return nil, errors.New("offline")
		}
		return &http.Response{
			StatusCode: http.StatusOK,
			Header:     http.Header{"Content-Type": []string{"application/json"}},
			Body: io.NopCloser(strings.NewReader(
				`{"kind":"PodList","apiVersion":"v1","metadata":{},"items":[{"kind":"Pod","apiVersion":"v1","metadata":{"name":"one","namespace":"default"}}]}`)),
		}, nil
	})
	watcher := &ResourceWatcher{pollRetryDelay: 5 * time.Millisecond}
	done := make(chan struct{})
	go func() {
		watcher.pollResource(ctx, WatchConfig{
			resourceType:  resources.ResourceTypePod,
			getter:        restClient,
			pollingPeriod: time.Hour,
		}, resourceStore)
		close(done)
	}()

	select {
	case got := <-attempted:
		require.Equal(t, 1, got)
	case <-time.After(time.Second):
		t.Fatal("poller did not make the first attempt")
	}
	select {
	case got := <-attempted:
		require.Equal(t, 2, got)
	case <-time.After(time.Second):
		t.Fatal("poller did not retry the failed attempt")
	}
	require.Eventually(t, func() bool {
		return resourceStore.GetStats().ItemPerNamespace["default"] == 1
	}, time.Second, time.Millisecond, "successful retry should replace store state")

	cancel()
	select {
	case <-done:
	case <-time.After(time.Second):
		t.Fatal("poller did not stop after cancellation")
	}
}

func TestPollResourceCancellationAfterFailedAttempt(t *testing.T) {
	_, resourceStore := storetest.GetTestPodStore(t)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	attempted := make(chan struct{}, 1)
	restClient := podListRESTClient(func(*http.Request) (*http.Response, error) {
		attempted <- struct{}{}
		return nil, errors.New("offline")
	})
	watcher := &ResourceWatcher{}
	done := make(chan struct{})
	go func() {
		watcher.pollResource(ctx, WatchConfig{
			resourceType:  resources.ResourceTypePod,
			getter:        restClient,
			pollingPeriod: time.Hour,
		}, resourceStore)
		close(done)
	}()

	<-attempted
	cancel()
	select {
	case <-done:
	case <-time.After(time.Second):
		t.Fatal("poller did not stop during backoff")
	}
}
