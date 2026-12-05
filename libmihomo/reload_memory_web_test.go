package libmihomo

import (
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/tunnel"
)

// Runs in the isolated, live session in TestReloadRefusesBeforeApplyingCandidate.
func checkWebReload(t *testing.T, available *int64, dir string) {
	t.Helper()
	const candidate = `{"payload":"log-level: debug\nrules: [\"MATCH,REJECT\"]\n"}`
	check := func(body string, length int64, wantStatus int, wantMemoryErr bool) {
		t.Helper()
		status, err := reloadFromController(strings.NewReader(body), length, false)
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
