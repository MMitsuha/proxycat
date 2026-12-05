package libmihomo

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/metacubex/mihomo/component/scriptjob"
	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/rewrite"
)

// Log persistence: every time the tunnel comes up the host app calls
// StartLogFile, which subscribes to mihomo's log observable and copies
// events at or above the recording level to a fresh file in the configured directory.
// The host app then lists / displays / deletes these files from its UI.
//
// Subscribing here is independent of the gRPC SubscribeLogs in
// command_server.go, so the streaming Log tab and the on-disk log file
// receive the same events without affecting each other.

type logFileSession struct {
	path     string
	dir      string
	file     *os.File
	pump     *logPump
	captures *captureStore
}

var (
	logFileDir     atomicString
	logTimeZone    atomic.Pointer[time.Location]
	sessionMu      sync.Mutex
	currentSession *logFileSession
)

// SetLogFileDir tells the persist layer where to drop session log files.
// On iOS this should be a path inside the App Group container so the
// host app can also read the files. Pass "" to clear. Must be called
// before StartLogFile.
func SetLogFileDir(path string) {
	logFileDir.Store(path)
}

// SetLogTimeZone installs the device's zoneinfo rules for saved logs and cron jobs. Go's
// time.Local is UTC on iOS. The offset covers fixed zones without TZif data.
func SetLogTimeZone(name string, data []byte, offsetSeconds int) {
	location, err := time.LoadLocationFromTZData(name, data)
	if err != nil {
		location = time.FixedZone(name, offsetSeconds)
	}
	logTimeZone.Store(location)
	scriptjob.Active.SetLocation(location)
}

func logTimeNow() time.Time {
	now := time.Now()
	if location := logTimeZone.Load(); location != nil {
		return now.In(location)
	}
	return now
}

// StartLogFile opens a new timestamped log file in the configured
// directory and begins copying mihomo events at the selected level or higher. Returns
// the absolute path of the file. Idempotent: a second call while a
// session is already active returns the existing path without rotating.
//
// Filenames look like `mihomo-20260428-153045+0800.log`. If a same-second
// reconnect happens, a `-N` suffix is appended so each session keeps
// its own file.
func StartLogFile() (string, error) {
	return startLogFile(false)
}

// StartLogFileWithCapture also records MITM matches. Call only after the
// capture directory has been successfully excluded from device backups.
func StartLogFileWithCapture() (string, error) {
	return startLogFile(true)
}

func startLogFile(captureEnabled bool) (string, error) {
	sessionMu.Lock()
	if currentSession != nil {
		path := currentSession.path
		dir := currentSession.dir
		writeActiveLogMarker(dir, path)
		sessionMu.Unlock()
		return path, nil
	}
	sessionMu.Unlock()

	dir := logFileDir.Load()
	if dir == "" {
		return "", fmt.Errorf("log file directory not set")
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return "", err
	}

	startedAt := logTimeNow()
	base := fmt.Sprintf("mihomo-%s", startedAt.Format("20060102-150405-0700"))
	var (
		path string
		f    *os.File
		err  error
	)
	for i := range 100 {
		name := base
		if i > 0 {
			name = fmt.Sprintf("%s-%d", base, i)
		}
		path = filepath.Join(dir, name+".log")
		f, err = os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_EXCL, 0o644)
		if err == nil {
			break
		}
		if !os.IsExist(err) {
			return "", err
		}
		f = nil
	}
	if f == nil {
		return "", fmt.Errorf("could not create log file in %s", dir)
	}

	// Claim ownership before subscribing to the log observable: if a
	// racing StartLogFile won between our two locks, roll back the file
	// without ever creating a stray subscription.
	sessionMu.Lock()
	if currentSession != nil {
		existing := currentSession.path
		dir := currentSession.dir
		writeActiveLogMarker(dir, existing)
		sessionMu.Unlock()
		_ = f.Close()
		_ = os.Remove(path)
		return existing, nil
	}

	s := &logFileSession{path: path, dir: dir, file: f}
	header := fmt.Sprintf("=== mihomo session started %s ===\n",
		startedAt.Format(time.RFC3339))
	_, _ = f.WriteString(header)

	// Start the pump while still holding sessionMu so currentSession is
	// never observed with a nil pump. log.Subscribe is essentially free
	// (a slice append behind a mutex inside mihomo); the goroutine
	// itself starts non-blocking.
	s.pump = startLogPump(func(event log.Event) {
		// Uppercase the level so this file's lines look identical in
		// shape to the Swift-side proxycat-*.log written by
		// ProxyCatLogPersistence ([INFO], [DEBUG], …). mihomo's own
		// LogLevel.String returns lowercase; we don't want the two
		// log files in the same directory to disagree on case for no
		// reason a reader can divine.
		line := fmt.Sprintf(
			"%s [%s] %s\n",
			logTimeNow().Format("2006-01-02T15:04:05.000Z07:00"),
			strings.ToUpper(event.LogLevel.String()),
			event.Payload,
		)
		_, _ = s.file.WriteString(line)
	})
	if captureEnabled {
		s.captures = startCaptureStore(dir)
		rewrite.SetCaptureCallbacks(s.captures.generation, s.captures.enqueue)
	}
	currentSession = s
	writeActiveLogMarker(dir, path)
	sessionMu.Unlock()

	return path, nil
}

// StopLogFile flushes and closes the active log file. Safe to call
// multiple times; also called automatically from Stop() so the file
// always closes cleanly even if the host app forgets.
func StopLogFile() {
	sessionMu.Lock()
	s := currentSession
	currentSession = nil
	if s != nil && s.captures != nil {
		rewrite.SetCaptureSink(nil)
		s.captures.close()
	}
	sessionMu.Unlock()
	if s == nil {
		return
	}
	s.pump.Close()
	removeActiveLogMarker(s.dir, s.path)
	_, _ = fmt.Fprintf(s.file, "=== mihomo session ended %s ===\n",
		logTimeNow().Format(time.RFC3339))
	_ = s.file.Sync()
	_ = s.file.Close()
}

// CurrentLogFilePath returns the process-local active log file path, or
// "" if no session is currently being persisted in this Go runtime.
// Cross-process host UI state should use the active log marker instead.
func CurrentLogFilePath() string {
	sessionMu.Lock()
	defer sessionMu.Unlock()
	if currentSession == nil {
		return ""
	}
	return currentSession.path
}

const activeLogMarkerName = ".active-log-path"

func activeLogMarkerPath(dir string) string {
	return filepath.Join(dir, activeLogMarkerName)
}

func writeActiveLogMarker(dir, path string) {
	if dir == "" || path == "" {
		return
	}
	if err := os.WriteFile(activeLogMarkerPath(dir), []byte(path+"\n"), 0o644); err != nil {
		log.Warnln("[log] write active marker: %v", err)
	}
}

func removeActiveLogMarker(dir, path string) {
	if dir == "" {
		return
	}
	marker := activeLogMarkerPath(dir)
	data, err := os.ReadFile(marker)
	switch {
	case err == nil:
		if string(data) != path+"\n" {
			return
		}
	case os.IsNotExist(err):
		return
	default:
		log.Warnln("[log] read active marker: %v", err)
		return
	}
	if err := os.Remove(marker); err != nil && !os.IsNotExist(err) {
		log.Warnln("[log] remove active marker: %v", err)
	}
}
