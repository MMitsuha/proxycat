package libmihomo

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/rewrite"
)

const (
	captureRecordLimit       = 100
	initialCaptureGeneration = "initial"
)

var captureName = regexp.MustCompile(`^([0-9]{13})-[0-9]{19}-[0-9]+(?:-(initial|g[0-9a-f]{32}))?\.json$`)
var captureGeneration = regexp.MustCompile(`^g[0-9a-f]{32}$`)

type captureStore struct {
	dir    string
	mu     sync.Mutex
	closed bool
	queue  chan rewrite.CaptureEvent
	done   chan struct{}
}

func startCaptureStore(logDir string) *captureStore {
	s := &captureStore{dir: filepath.Join(logDir, "MITM"), queue: make(chan rewrite.CaptureEvent, 8), done: make(chan struct{})}
	go s.run()
	return s
}

// A packet handler only hands off an immutable, size-limited snapshot. During
// a burst keep the most recent events, even if the disk writer has stalled.
func (s *captureStore) enqueue(event rewrite.CaptureEvent) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return
	}
	select {
	case s.queue <- event:
		return
	default:
	}
	// The worker may already have made room after the first send attempt.
	select {
	case <-s.queue:
	default:
	}
	s.queue <- event
}

func (s *captureStore) close() {
	s.mu.Lock()
	if !s.closed {
		s.closed = true
		close(s.queue)
	}
	s.mu.Unlock()
	<-s.done
}

func (s *captureStore) run() {
	dir := s.dir
	defer close(s.done)
	// The extension can be killed between writing a temporary file and rename.
	// Reclaim such files before this session starts publishing.
	if err := prepareCaptureDirectory(dir); err == nil {
		_ = pruneCaptureFiles(dir, true)
	}
	reported := false
	for event := range s.queue {
		err := persistCapture(dir, event)
		if err == nil {
			err = pruneCaptureFiles(dir, false)
		}
		if err != nil && !reported {
			log.Warnln("[MITM] could not persist capture history")
		}
		reported = err != nil
	}
}

// Swift creates this directory and marks it excluded from backups before enabling capture.
func prepareCaptureDirectory(dir string) error {
	info, err := os.Lstat(dir)
	if err != nil {
		return err
	}
	if !info.IsDir() {
		return fmt.Errorf("expected a directory for MITM captures")
	}
	if info.Mode().Perm() != 0700 {
		return os.Chmod(dir, 0700)
	}
	return nil
}

// Older app versions wrote a millisecond cutoff instead of a generation.
type captureMarker struct {
	generation   string
	legacyCutoff int64
}

func readCaptureMarker(dir string) (captureMarker, error) {
	marker := captureMarker{generation: initialCaptureGeneration}
	data, err := os.ReadFile(filepath.Join(dir, ".cleared-through"))
	if os.IsNotExist(err) {
		return marker, nil
	}
	if err != nil {
		return captureMarker{}, err
	}
	token := strings.TrimSpace(string(data))
	if captureGeneration.MatchString(token) {
		marker.generation = token
		return marker, nil
	}
	marker.legacyCutoff, err = strconv.ParseInt(token, 10, 64)
	return marker, err
}

// Sample at match start, so a clear also retires in-flight and queued rewrites.
func (s *captureStore) generation() string {
	marker, err := readCaptureMarker(s.dir)
	if err != nil {
		return ""
	}
	return marker.generation
}

func (m captureMarker) includes(timestamp, generation string) bool {
	if generation != "" {
		return generation == m.generation
	}
	// Only untagged files can have been subject to the legacy cutoff.
	stamp, _ := strconv.ParseInt(timestamp, 10, 64)
	return m.generation == initialCaptureGeneration && stamp > m.legacyCutoff
}

func persistCapture(dir string, event rewrite.CaptureEvent) error {
	if err := prepareCaptureDirectory(dir); err != nil {
		return err
	}
	marker, err := readCaptureMarker(dir)
	if err != nil || event.Generation != marker.generation {
		return err
	}
	// Include writer time and a unique suffix for records matched in the same
	// millisecond. The app reads only .json files published by atomic rename.
	pattern := fmt.Sprintf(".%013d-%019d-*-%s.tmp", event.Timestamp, time.Now().UnixNano(), event.Generation)
	f, err := os.CreateTemp(dir, pattern)
	if err != nil {
		return err
	}
	temp := f.Name()
	defer os.Remove(temp)
	err = json.NewEncoder(f).Encode(event)
	closeErr := f.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	name := strings.TrimSuffix(strings.TrimPrefix(filepath.Base(temp), "."), ".tmp") + ".json"
	return os.Rename(temp, filepath.Join(dir, name))
}

// ReadDir returns entries in lexical (here chronological) order. Reread the
// directory so deletions made from the host app take effect on the next write.
func pruneCaptureFiles(dir string, removeTemps bool) error {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return err
	}
	// Recheck the marker after rename: clear may have listed the directory
	// while the record was still a temporary file.
	marker, err := readCaptureMarker(dir)
	if err != nil {
		return err
	}
	var files, expired []string
	for _, entry := range entries {
		name := entry.Name()
		if !entry.Type().IsRegular() {
			continue
		}
		if match := captureName.FindStringSubmatch(name); match != nil {
			if marker.includes(match[1], match[2]) {
				files = append(files, name)
			} else {
				expired = append(expired, name)
			}
		} else if removeTemps && strings.HasPrefix(name, ".") && strings.HasSuffix(name, ".tmp") {
			candidate := strings.TrimSuffix(name[1:], ".tmp") + ".json"
			if captureName.MatchString(candidate) {
				_ = os.Remove(filepath.Join(dir, name))
			}
		}
	}
	expired = append(expired, files[:max(0, len(files)-captureRecordLimit)]...)
	for _, name := range expired {
		if err := os.Remove(filepath.Join(dir, name)); err != nil && !os.IsNotExist(err) {
			return err
		}
	}
	return nil
}
