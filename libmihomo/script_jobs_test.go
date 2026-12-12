package libmihomo

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/metacubex/mihomo/component/scriptjob"
)

func TestScriptJobsFollowCoreLifecycle(t *testing.T) {
	// Running the core initializes process-wide listeners and caches.
	const child = "PROXYCAT_JOB_TEST_DIR"
	dir := os.Getenv(child)
	if dir == "" {
		cmd := exec.Command(os.Args[0], "-test.run=^TestScriptJobsFollowCoreLifecycle$")
		cmd.Env = append(os.Environ(), child+"="+t.TempDir(), "SKIP_SYSTEM_IPV6_CHECK=true")
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("job lifecycle: %v\n%s", err, out)
		}
		return
	}
	SetHomeDir(dir)
	SetProfilesDir(dir)
	SetProfileIndexPath(filepath.Join(dir, "index.json"))
	SetRuntimeSettingsPath(filepath.Join(dir, "settings.json"))
	write := func(path, data string) {
		t.Helper()
		if err := os.WriteFile(path, []byte(data), 0600); err != nil {
			t.Fatal(err)
		}
	}
	write(settingsPath.Load(), `{"activeProfileID":"test","disableExternalController":true}`)
	write(profileIndexPath.Load(), `[{"id":"test","fileName":"test.yaml"}]`)
	path := filepath.Join(dir, "test.yaml")
	const profile = `mitm:
  enable: true
  jobs:
    - name: echo
      cron: '0 0 1 1 *'
      script: |
        function run(event, done) { done(event.trigger + event.input) }
`
	write(path, profile)
	if err := Start(); err != nil {
		t.Fatal(err)
	}
	defer Stop()
	var jobs []scriptjob.Info
	if got := listScriptJobs(); json.Unmarshal([]byte(got), &jobs) != nil || len(jobs) != 1 ||
		jobs[0].Name != "echo" || jobs[0].Cron != "0 0 1 1 *" || jobs[0].ID == "" {
		t.Fatalf("active jobs %s", got)
	}
	write(path, strings.Replace(profile, "0 0 1 1 *", "61 0 1 1 *", 1))
	if err := Reload(); err == nil {
		t.Fatal("invalid cron accepted")
	}
	if got, err := runScriptJob(t.Context(), jobs[0].Name, jobs[0].ID, " text"); err != nil || got != "manual text" {
		t.Fatalf("failed reload displaced active job: %q %v", got, err)
	}
	write(path, strings.Replace(profile, "enable: true", "enable: false", 1))
	if err := Reload(); err != nil || listScriptJobs() != "[]" {
		t.Fatalf("disabled jobs %s, err %v", listScriptJobs(), err)
	}
	write(path, profile)
	if err := Reload(); err != nil {
		t.Fatal(err)
	}
	Stop()
	if got := listScriptJobs(); got != "[]" {
		t.Fatalf("stopped core retained jobs %s", got)
	}
}
