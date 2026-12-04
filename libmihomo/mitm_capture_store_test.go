package libmihomo

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/metacubex/mihomo/rewrite"
)

func TestCaptureStoreFlushesPrivateFilesAndSurvivesClear(t *testing.T) {
	logDir := t.TempDir()
	dir := filepath.Join(logDir, "MITM")
	if err := os.Mkdir(dir, 0700); err != nil {
		t.Fatal(err)
	}
	s := startCaptureStore(logDir)
	event := rewrite.CaptureEvent{
		Timestamp: 1710000000000, Phase: "request", Action: "request-body", Rule: "example",
		URL: "https://example.test", Outcome: "rewritten", DurationMs: 1.5,
		Before: rewrite.CaptureSnapshot{Body: "original"},
		After:  rewrite.CaptureSnapshot{Body: "updated"},
	}
	event.Generation = s.generation()
	s.enqueue(event)
	s.close()
	s.enqueue(event) // A callback already in flight at unregister must be harmless.
	entries, err := os.ReadDir(dir)
	if err != nil || len(entries) != 1 {
		t.Fatalf("files after flush: %v, %v", entries, err)
	}
	name := entries[0].Name()
	if !strings.HasPrefix(name, "1710000000000-") || !strings.HasSuffix(name, ".json") {
		t.Fatalf("unexpected filename %s", name)
	}
	path := filepath.Join(dir, name)
	for path, want := range map[string]os.FileMode{dir: 0700, path: 0600} {
		info, err := os.Stat(path)
		if err != nil || info.Mode().Perm() != want {
			t.Fatalf("wrong permissions on %s: %v (%v)", path, info, err)
		}
	}
	data, err := os.ReadFile(path)
	var got rewrite.CaptureEvent
	event.Generation = "" // The generation belongs to the filename, not the JSON record.
	if err != nil || json.Unmarshal(data, &got) != nil || got != event {
		t.Fatalf("incomplete record: %s (%v)", data, err)
	}
	s = startCaptureStore(logDir)
	event.Generation = s.generation()
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	s.enqueue(event)
	s.enqueue(event)
	s.close()
	entries, err = os.ReadDir(dir)
	if err != nil || len(entries) != 2 {
		t.Fatalf("same millisecond records after clearing: %v, %v", entries, err)
	}
}

func TestCaptureStorePrunesAcrossSessions(t *testing.T) {
	logDir := t.TempDir()
	dir := filepath.Join(logDir, "MITM")
	if err := os.Mkdir(dir, 0700); err != nil {
		t.Fatal(err)
	}
	for i := range 100 {
		name := fmt.Sprintf("%013d-0000000000000000001-10.json", 1710000000000+i)
		if err := os.WriteFile(filepath.Join(dir, name), []byte("{}"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	s := startCaptureStore(logDir)
	s.enqueue(rewrite.CaptureEvent{Timestamp: 1710000000100, Generation: s.generation()})
	s.close()
	entries, err := os.ReadDir(dir)
	if err != nil || len(entries) != 100 || !strings.HasPrefix(entries[0].Name(), "1710000000001-") {
		t.Fatalf("retention failed: %v (%v)", entries, err)
	}
}

func TestCaptureStoreSecuresPreexistingDirectory(t *testing.T) {
	dir := t.TempDir()
	if err := os.Chmod(dir, 0755); err != nil {
		t.Fatal(err)
	}
	if err := persistCapture(dir, rewrite.CaptureEvent{Timestamp: 1710000000000, Generation: "initial"}); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(dir)
	if err != nil || info.Mode().Perm() != 0700 {
		t.Fatalf("existing capture directory must be private: %v (%v)", info, err)
	}
}

func TestCaptureStoreKeepsNewestWhenWorkerBusy(t *testing.T) {
	s := &captureStore{queue: make(chan rewrite.CaptureEvent, 2)}
	for i := int64(1); i <= 5; i++ {
		s.enqueue(rewrite.CaptureEvent{Timestamp: i})
	}
	for _, want := range []int64{4, 5} {
		if event := <-s.queue; event.Timestamp != want {
			t.Fatalf("got timestamp %d, want %d", event.Timestamp, want)
		}
	}
}

func TestCaptureStoreClearDiscardsBacklogAndLatePublication(t *testing.T) {
	dir := t.TempDir()
	const generation = "g1234567890abcdef1234567890abcdef"
	s := &captureStore{dir: dir, queue: make(chan rewrite.CaptureEvent, 8), done: make(chan struct{})}
	// One match is queued; another began before the clear but is still running.
	delayed := rewrite.CaptureEvent{Timestamp: 1900000000200, Generation: s.generation()}
	s.enqueue(delayed)
	if err := os.WriteFile(filepath.Join(dir, ".cleared-through"), []byte(generation), 0600); err != nil {
		t.Fatal(err)
	}
	s.enqueue(delayed)
	s.enqueue(rewrite.CaptureEvent{Timestamp: 1600000000000, Generation: s.generation()})
	go s.run()
	s.close()
	// Simulate a stale record renamed while the host was clearing.
	stale := filepath.Join(dir, "1900000000190-0000000000000000001-10-initial.json")
	if err := os.WriteFile(stale, []byte("{}"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := pruneCaptureFiles(dir, false); err != nil {
		t.Fatal(err)
	}
	entries, err := os.ReadDir(dir)
	if err != nil || len(entries) != 2 || entries[0].Name() != ".cleared-through" || !strings.HasPrefix(entries[1].Name(), "1600000000000-") || !strings.HasSuffix(entries[1].Name(), generation+".json") {
		t.Fatalf("unexpected records after clear: %v (%v)", entries, err)
	}
}

func TestCaptureStoreAcceptsNewMatchesBehindLegacyCutoff(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, ".cleared-through"), []byte("1800000000000"), 0600); err != nil {
		t.Fatal(err)
	}
	// This untagged file was cleared by a previous app version.
	stale := filepath.Join(dir, "1700000000000-0000000000000000001-10.json")
	if err := os.WriteFile(stale, []byte("{}"), 0600); err != nil {
		t.Fatal(err)
	}
	s := &captureStore{dir: dir, queue: make(chan rewrite.CaptureEvent, 1), done: make(chan struct{})}
	s.enqueue(rewrite.CaptureEvent{Timestamp: 1600000000000, Generation: s.generation()})
	go s.run()
	s.close()
	files, err := os.ReadDir(dir)
	if err != nil || len(files) != 2 || files[0].Name() != ".cleared-through" || !strings.HasSuffix(files[1].Name(), "-initial.json") {
		t.Fatalf("legacy cutoff should apply only to the untagged file: %v (%v)", files, err)
	}
}

func TestCaptureStoreDoesNotRecreateMissingDirectory(t *testing.T) {
	logDir := t.TempDir()
	dir := filepath.Join(logDir, "MITM")
	if err := os.Mkdir(dir, 0700); err != nil {
		t.Fatal(err)
	}
	s := startCaptureStore(logDir)
	event := rewrite.CaptureEvent{Timestamp: 1710000000000, Generation: s.generation()}
	if err := os.Remove(dir); err != nil {
		t.Fatal(err)
	}
	s.enqueue(event)
	s.close()
	if _, err := os.Stat(dir); !os.IsNotExist(err) {
		t.Fatalf("missing backup-excluded directory was recreated: %v", err)
	}
}
