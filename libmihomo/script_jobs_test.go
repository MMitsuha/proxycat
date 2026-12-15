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
	checkNotificationModule(t, dir)
	Stop()
	if got := listScriptJobs(); got != "[]" {
		t.Fatalf("stopped core retained jobs %s", got)
	}
}

func checkNotificationModule(t *testing.T, dir string) {
	t.Helper()
	source, err := os.ReadFile("../docs/examples/module-notification.yaml")
	if err != nil {
		t.Fatal(err)
	}
	catalog, err := json.Marshal([]moduleInput{{ID: "cc2052eb-c5e0-42ee-8200-2fa402fc9d6d", Enabled: true, Source: string(source)}})
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, "modules.json")
	if err := os.WriteFile(path, catalog, 0600); err != nil {
		t.Fatal(err)
	}
	SetModuleFilePath(path)
	if err := Reload(); err != nil {
		t.Fatal(err)
	}
	sink := new(notificationSink)
	SetRichScriptNotifier(sink)
	defer SetRichScriptNotifier(nil)
	// Darwin limits Unix socket path length; t.TempDir() may exceed it.
	socketDir, err := os.MkdirTemp("/tmp", "pc-tap-")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(socketDir)
	socket := filepath.Join(socketDir, "tap.sock")
	if err := StartCommandServer(socket); err != nil {
		t.Fatal(err)
	}
	defer StopCommandServer()
	client := NewCommandClient(nil, nil)
	if err := client.Connect(socket); err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	run := func(name string) string {
		t.Helper()
		for _, job := range scriptjob.Active.List() {
			if job.RawName != name {
				continue
			}
			reply, err := client.RunScriptJob(job.Name, job.ID, "button")
			if err != nil {
				t.Fatal(err)
			}
			return reply.Output
		}
		t.Fatalf("missing job: %s", name)
		return ""
	}
	if got := run("Preview"); got != "Queued" || len(sink.notices) != 1 {
		t.Fatalf("unexpected result %q", got)
	}
	notice := sink.notices[0]
	if notice.Body != "News, Books" || notice.MediaBase64 == "" {
		t.Fatalf("unexpected content: %+v", notice)
	}
	if got := run("Latest"); !strings.Contains(got, "None") {
		t.Fatalf("unexpected initial panel: %s", got)
	}
	if err := client.HandleNotificationTap(notice.Token); err != nil {
		t.Fatal(err)
	}
	if got := run("Latest"); !strings.Contains(got, "News, Books") {
		t.Fatalf("tap not delivered: %s", got)
	}
}
