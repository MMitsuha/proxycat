package libmihomo

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/metacubex/mihomo/log"
)

func TestActiveLogMarkerRoundTrip(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "mihomo-test.log")

	writeActiveLogMarker(dir, path)

	data, err := os.ReadFile(activeLogMarkerPath(dir))
	if err != nil {
		t.Fatalf("read active marker: %v", err)
	}
	if got, want := string(data), path+"\n"; got != want {
		t.Fatalf("active marker = %q, want %q", got, want)
	}

	removeActiveLogMarker(dir, path)

	if _, err := os.Stat(activeLogMarkerPath(dir)); !os.IsNotExist(err) {
		t.Fatalf("active marker still exists after remove: %v", err)
	}
}

func TestRemoveActiveLogMarkerKeepsDifferentSession(t *testing.T) {
	dir := t.TempDir()
	activePath := filepath.Join(dir, "mihomo-active.log")
	stalePath := filepath.Join(dir, "mihomo-stale.log")

	writeActiveLogMarker(dir, activePath)
	removeActiveLogMarker(dir, stalePath)

	data, err := os.ReadFile(activeLogMarkerPath(dir))
	if err != nil {
		t.Fatalf("read active marker: %v", err)
	}
	if got, want := string(data), activePath+"\n"; got != want {
		t.Fatalf("active marker = %q, want %q", got, want)
	}
}

func TestSessionLogRecordsTimeZone(t *testing.T) {
	SetLogFileDir(t.TempDir())
	previousZone := logTimeZone.Load()
	t.Cleanup(func() {
		StopLogFile()
		SetLogFileDir("")
		logTimeZone.Store(previousZone)
	})
	SetLogTimeZone("Nepal", nil, 5*60*60+45*60)
	path, err := StartLogFile()
	if err != nil {
		t.Fatal(err)
	}

	name := strings.TrimSuffix(strings.TrimPrefix(filepath.Base(path), "mihomo-"), ".log")
	startedAt, err := time.Parse("20060102-150405-0700", name)
	if err != nil || !strings.HasSuffix(name, "+0545") {
		t.Fatalf("filename should record the opening (+0545) offset: %s, %v", name, err)
	}
	SetLogTimeZone("Newfoundland Standard Time", nil, -(3*60*60 + 30*60))
	log.Warnln("time zone change")
	deadline := time.Now().Add(2 * time.Second)
	for {
		data, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		if strings.Contains(string(data), " [WARNING] time zone change") {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("timed out waiting for log event")
		}
		time.Sleep(time.Millisecond)
	}
	StopLogFile()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(strings.TrimSpace(string(data)), "\n")
	if len(lines) != 3 {
		t.Fatalf("unexpected session log: %q", data)
	}
	if want := "=== mihomo session started " + startedAt.Format(time.RFC3339) + " ==="; lines[0] != want {
		t.Errorf("opening header = %q, want %q", lines[0], want)
	}
	stamp, _, _ := strings.Cut(lines[1], " [WARNING] time zone change")
	if _, err := time.Parse(time.RFC3339Nano, stamp); err != nil || !strings.HasSuffix(stamp, "-03:30") {
		t.Errorf("event should record the updated (-03:30) offset: %q", stamp)
	}
	if !strings.HasSuffix(lines[2], "-03:30 ===") {
		t.Errorf("closing header should record the updated offset: %q", lines[2])
	}
}

func TestSessionLogCaptureRequiresOptIn(t *testing.T) {
	for _, tc := range []struct {
		name        string
		start       func() (string, error)
		wantCapture bool
	}{
		{"ordinary session", StartLogFile, false},
		{"capture session", StartLogFileWithCapture, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			captureDir := filepath.Join(dir, "MITM")
			if err := os.Mkdir(captureDir, 0700); err != nil {
				t.Fatal(err)
			}
			// Only a capture worker reclaims a previous session's temporary files.
			abandoned := filepath.Join(captureDir, ".1710000000000-0000000000000000001-10-initial.tmp")
			if err := os.WriteFile(abandoned, []byte("partial"), 0600); err != nil {
				t.Fatal(err)
			}
			previous := logFileDir.Load()
			SetLogFileDir(dir)
			t.Cleanup(func() {
				StopLogFile()
				SetLogFileDir(previous)
			})
			path, err := tc.start()
			if err != nil {
				t.Fatal(err)
			}
			StopLogFile()
			if _, err := os.Stat(path); err != nil {
				t.Fatalf("session log missing: %v", err)
			}
			_, err = os.Stat(abandoned)
			if tc.wantCapture && !os.IsNotExist(err) {
				t.Fatalf("capture worker did not reclaim abandoned file: %v", err)
			}
			if !tc.wantCapture && err != nil {
				t.Fatalf("ordinary logging touched capture directory: %v", err)
			}
		})
	}
}
