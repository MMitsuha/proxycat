package libmihomo

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/rewrite"
	"github.com/metacubex/mihomo/tunnel"
	pb "github.com/proxycat/libmihomo/proto/command"
)

func TestControllerReloadDispatchesEventToNewModule(t *testing.T) {
	profile := tunnelTestSession(t)
	if profile == "" {
		return
	}
	if err := Start(); err != nil {
		t.Fatal(err)
	}
	defer Stop()
	const script = "https://assets.example.org/event.js"
	catalog, err := json.Marshal([]moduleInput{{
		ID: "cc2052eb-c5e0-42ee-8200-2fa402fc9d6d", Enabled: true,
		Source:  "[Script]\nReload = type=event,event-name=profile-reloaded,script-path=" + script,
		Scripts: map[string]string{script: `$notification.post("Reload","",$event.event);$done({})`},
	}})
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(filepath.Dir(profile), "modules.json")
	writeTunnelTestFile(t, path, string(catalog))
	SetModuleFilePath(path)
	seen := make(chan string, 2)
	rewrite.SetScriptNotifier(func(_, body string) bool { seen <- body; return true })
	defer rewrite.SetScriptNotifier(nil)
	reload := func(body string, want int) {
		t.Helper()
		status, err := reloadFromController(t.Context(), strings.NewReader(body), int64(len(body)), true)
		if status != want {
			t.Fatalf("reload returned %d, want %d: %v", status, want, err)
		}
	}
	reload(`{"payload":"rules: ['MATCH,REJECT']"}`, http.StatusNoContent)
	select {
	case event := <-seen:
		if event != "profile-reloaded" {
			t.Fatalf("unexpected event %q", event)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("new module did not receive reload event")
	}
	reload(`{"payload":"[invalid"}`, http.StatusBadRequest)
	select {
	case event := <-seen:
		t.Fatalf("unexpected additional event %q", event)
	case <-time.After(100 * time.Millisecond):
	}
}

func TestControllerReloadDoesNotBlockStopOrApplyAfterRestart(t *testing.T) {
	if tunnelTestSession(t) == "" {
		return
	}
	if err := Start(); err != nil {
		t.Fatal(err)
	}
	defer Stop()
	reader, writer := io.Pipe()
	defer writer.Close()
	defer reader.Close()
	result := make(chan int, 1)
	go func() {
		status, _ := reloadFromController(context.Background(), reader, -1, true)
		result <- status
	}()
	// The first write finishes only after the reload has started consuming the body.
	wrote := make(chan error, 1)
	go func() {
		_, err := io.WriteString(writer, `{"payload":`)
		wrote <- err
	}()
	select {
	case err := <-wrote:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("controller reload did not start reading")
	}
	stopped := make(chan struct{})
	go func() {
		Stop()
		close(stopped)
	}()
	select {
	case <-stopped:
	case <-time.After(2 * time.Second):
		_ = writer.Close()
		t.Fatal("Stop waited for the paused controller upload")
	}
	if err := Start(); err != nil {
		t.Fatal(err)
	}
	if _, err := io.WriteString(writer, `"rules: ['MATCH,REJECT']"}`); err != nil {
		t.Fatal(err)
	}
	_ = writer.Close()
	select {
	case status := <-result:
		if status != http.StatusServiceUnavailable {
			t.Fatalf("previous session's reload status = %d, want 503", status)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("controller reload did not finish")
	}
	if rules := tunnel.Rules(); len(rules) != 1 || rules[0].Adapter() != "DIRECT" {
		t.Fatal("previous session's reload displaced the current session's rules")
	}
}

func TestControllerReloadRetriesFailedUnixListener(t *testing.T) {
	if tunnelTestSession(t) == "" {
		return
	}
	dir, err := os.MkdirTemp("/tmp", "pctl-retry-")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(dir)
	parent := filepath.Join(dir, "controller")
	writeTunnelTestFile(t, parent, "not a directory")
	SetControllerSocketPath(filepath.Join(parent, "http.sock"))
	if err := Start(); err != nil {
		t.Fatal(err)
	}
	defer Stop()
	check := func(wantReachable bool) {
		t.Helper()
		ctx, cancel := context.WithTimeout(context.Background(), time.Second)
		defer cancel()
		response, err := doControllerRequest(ctx, &pb.ControllerRequestRequest{Method: "GET", Path: "/version"})
		reachable := err == nil && response.Status == http.StatusOK
		if reachable != wantReachable {
			t.Fatalf("controller reachable = %t, want %t, response = %v, error = %v", reachable, wantReachable, response, err)
		}
	}
	check(false)
	if err := os.Remove(parent); err != nil {
		t.Fatal(err)
	}
	if err := Reload(); err != nil {
		t.Fatal(err)
	}
	check(true)
	Stop()
	check(false)
	if err := Start(); err != nil {
		t.Fatal(err)
	}
	check(true)
}

// Runs in the isolated, live session in TestReloadRefusesBeforeApplyingCandidate.
func checkWebReload(t *testing.T, available *int64, dir string) {
	t.Helper()
	const candidate = `{"payload":"log-level: debug\nrules: [\"MATCH,REJECT\"]\n"}`
	check := func(body string, length int64, wantStatus int, wantMemoryErr bool) {
		t.Helper()
		status, err := reloadFromController(context.Background(), strings.NewReader(body), length, false)
		if status != wantStatus || errors.Is(err, errReloadMemory) != wantMemoryErr {
			t.Fatalf("web reload: status %d, err %v, want status %d memory error %t", status, err, wantStatus, wantMemoryErr)
		}
	}
	*available = 0
	check(candidate, -1, http.StatusInsufficientStorage, true)
	*available = 20 << 20
	check(candidate, 32<<20, http.StatusInsufficientStorage, true)
	// Unknown-length (chunked) input must stay bounded too.
	check(candidate+strings.Repeat(" ", 6<<20), -1, http.StatusInsufficientStorage, true)
	path := filepath.Join(dir, "web-candidate.yaml")
	if err := os.WriteFile(path, []byte("[invalid"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Truncate(path, 8<<20); err != nil {
		t.Fatal(err)
	}
	check(fmt.Sprintf(`{"path":%q}`, path), -1, http.StatusInsufficientStorage, true)
	check(`{"path":"relative.yaml"}`, -1, http.StatusBadRequest, false)
	if rules := tunnel.Rules(); len(rules) != 1 || rules[0].Adapter() != "DIRECT" {
		t.Fatal("refused web reload displaced live rules")
	}
	check(candidate, int64(len(candidate)), http.StatusNoContent, false)
	if got := log.Level(); got != log.WARNING {
		t.Errorf("controller reload with debug config applied %s, want app default warning", got)
	}
	if rules := tunnel.Rules(); len(rules) != 1 || rules[0].Adapter() != "REJECT" {
		t.Fatal("web reload did not apply the candidate after headroom recovered")
	}
}
