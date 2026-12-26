package libmihomo

import (
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/metacubex/mihomo/component/scriptjob"
	"github.com/metacubex/mihomo/log"
)

type e2eCommandDelegate struct {
	connected    chan struct{}
	disconnected chan string
	status       chan *CommandStatus
	logs         chan struct {
		level int
		msg   string
		ts    int64
	}
}

func newE2ECommandDelegate() *e2eCommandDelegate {
	return &e2eCommandDelegate{
		connected:    make(chan struct{}, 2),
		disconnected: make(chan string, 2),
		status:       make(chan *CommandStatus, 16),
		logs: make(chan struct {
			level int
			msg   string
			ts    int64
		}, 64),
	}
}

func (d *e2eCommandDelegate) OnConnected() {
	select {
	case d.connected <- struct{}{}:
	default:
	}
}

func (d *e2eCommandDelegate) OnDisconnected(message string) {
	select {
	case d.disconnected <- message:
	default:
	}
}

func (d *e2eCommandDelegate) OnStatus(s *CommandStatus) {
	select {
	case d.status <- s:
	default:
	}
}

func (d *e2eCommandDelegate) OnLog(level int, payload string, timestampNs int64) {
	select {
	case d.logs <- struct {
		level int
		msg   string
		ts    int64
	}{level, payload, timestampNs}:
	default:
	}
}

type e2eRichNotifier struct {
	notices chan scriptNotice
}

func (n *e2eRichNotifier) Post(payload string) bool {
	var parsed scriptNotice
	if json.Unmarshal([]byte(payload), &parsed) != nil {
		return false
	}
	select {
	case n.notices <- parsed:
		return true
	default:
		return false
	}
}

func waitForNotice(t *testing.T, ch <-chan scriptNotice, match func(scriptNotice) bool, desc string) scriptNotice {
	t.Helper()
	deadline := time.After(5 * time.Second)
	for {
		select {
		case note := <-ch:
			if match(note) {
				return note
			}
		case <-deadline:
			t.Fatalf("timed out waiting for rich notification: %s", desc)
		}
	}
}

func e2eCommandJobs(t *testing.T, client *CommandClient) []scriptjob.Info {
	t.Helper()
	data, err := client.ListScriptJobs()
	if err != nil {
		t.Fatalf("ListScriptJobs: %v", err)
	}
	var jobs []scriptjob.Info
	if err := json.Unmarshal(data, &jobs); err != nil {
		t.Fatalf("decode script jobs: %v", err)
	}
	return jobs
}

func TestE2ECommandIPCFullLifecycle(t *testing.T) {
	dir := runE2EChildProcess(t, "PROXYCAT_E2E_IPC_DIR")
	if dir == "" {
		return
	}

	// 1. Start local upstream HTTP server for real traffic through mixed-port.
	upstreamBody := strings.Repeat("proxycat-ipc-e2e-", 64)
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "text/plain")
		_, _ = w.Write([]byte(upstreamBody))
	}))
	defer upstream.Close()
	upstreamPort := upstream.Listener.Addr().(*net.TCPAddr).Port

	sockDir := testSocketDir(t)
	commandSock := filepath.Join(sockDir, "command.sock")
	controllerSock := filepath.Join(sockDir, "controller.sock")
	logDir := filepath.Join(dir, "logs")
	trafficDir := filepath.Join(dir, "traffic")
	if err := os.MkdirAll(trafficDir, 0o700); err != nil {
		t.Fatal(err)
	}

	// 2. Configure core paths, rich notifier, module jobs, and profiles.
	SetHomeDir(dir)
	SetProfilesDir(dir)
	SetMemoryLimit(256 << 20)
	SetLogFileDir(logDir)
	SetCommandSocketPath(commandSock)
	SetControllerSocketPath(controllerSock)
	SetRuntimeSettingsPath(filepath.Join(dir, "settings.json"))
	SetProfileIndexPath(filepath.Join(dir, "index.json"))
	SetModuleFilePath(filepath.Join(dir, "modules.json"))

	notifier := &e2eRichNotifier{notices: make(chan scriptNotice, 16)}
	SetRichScriptNotifier(notifier)
	defer SetRichScriptNotifier(nil)

	moduleCatalog, _ := json.Marshal([]moduleInput{{
		ID:           "mod-ipc-e2e",
		Enabled:      true,
		NetworkHosts: []string{"ipc.e2e.test"},
		Source: `#!name=IPC Module
[Panel]
StatusPanel = script-name=PanelDraw, title=Status, update-interval=60
[Script]
PanelDraw = type=generic,script-path=https://ipc.e2e.test/panel.js
NotifyJob = type=generic,script-path=https://ipc.e2e.test/notify.js
TapHandler = type=event,event-name=notification,script-path=https://ipc.e2e.test/tap.js
ReloadHandler = type=event,event-name=profile-reloaded,script-path=https://ipc.e2e.test/reload.js
`,
		Scripts: map[string]string{
			"https://ipc.e2e.test/panel.js":  `$done({title:"Status",content:"panel:"+$trigger});`,
			"https://ipc.e2e.test/notify.js": `$notification.post("IPC Notice","Sub","Trigger:"+$environment.params.node);$done("notified:"+$environment.params.node);`,
			"https://ipc.e2e.test/tap.js":    `$notification.post("TapAck","","tapped:"+$event.event);$done({});`,
			"https://ipc.e2e.test/reload.js": `$notification.post("ReloadAck","","reloaded-event");$done({});`,
		},
	}})
	writeTunnelTestFile(t, filepath.Join(dir, "modules.json"), string(moduleCatalog))

	mixedPort := reserveLoopbackPort(t)
	profileYAML := func(groupName string) string {
		return fmt.Sprintf(`mixed-port: %d
bind-address: 127.0.0.1
use-hosts: true
hosts:
  traffic.e2e.test: 127.0.0.1
proxy-groups:
  - name: %s
    type: select
    proxies: [DIRECT]
mitm:
  enable: true
  jobs:
    - name: echo-job
      kind: generic
      network-hosts: [ipc.e2e.test]
      script: 'function run(event) { return "job-ran:" + event.input; }'
rules:
  - MATCH,%s
`, mixedPort, groupName, groupName)
	}

	writeTunnelTestFile(t, filepath.Join(dir, "settings.json"), `{"activeProfileID":"p1","disableExternalController":true,"logLevel":2}`)
	writeTunnelTestFile(t, filepath.Join(dir, "index.json"), `[{"id":"p1","fileName":"p1.yaml"},{"id":"p2","fileName":"p2.yaml"}]`)
	writeTunnelTestFile(t, filepath.Join(dir, "p1.yaml"), profileYAML("MainGroup"))
	writeTunnelTestFile(t, filepath.Join(dir, "p2.yaml"), profileYAML("ReloadedGroup"))

	if err := ConfigureTrafficAnalysis(trafficDir, true, false); err != nil {
		t.Fatalf("ConfigureTrafficAnalysis: %v", err)
	}
	SetTrafficAnalysisNetwork("wifi")
	StartTrafficAnalysis(trafficDir)
	defer StopTrafficAnalysis()

	logPath, err := StartLogFile()
	if err != nil {
		t.Fatalf("StartLogFile: %v", err)
	}
	if err := Start(); err != nil {
		t.Fatalf("Start: %v", err)
	}
	defer func() {
		Stop()
		StopLogFile()
	}()

	proxyAddr := fmt.Sprintf("127.0.0.1:%d", mixedPort)
	waitForTCPReady(t, proxyAddr, 5*time.Second)

	// 3. Connect CommandClient over Unix socket with status + log streaming enabled.
	delegate := newE2ECommandDelegate()
	client := NewCommandClient(delegate, &CommandClientConfig{
		SubscribeStatus:  true,
		SubscribeLogs:    true,
		StatusIntervalMs: 100,
	})
	if err := client.Connect(commandSock); err != nil {
		t.Fatalf("CommandClient.Connect: %v", err)
	}
	defer client.Close()

	select {
	case <-delegate.connected:
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for OnConnected")
	}

	var firstStatus *CommandStatus
	select {
	case firstStatus = <-delegate.status:
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for initial CommandStatus")
	}
	if firstStatus.CounterEpoch == "" || firstStatus.MemoryBudget != 256<<20 {
		t.Fatalf("unexpected initial CommandStatus: %+v", firstStatus)
	}

	// 4. Live log level refresh + log stream verification.
	writeTunnelTestFile(t, filepath.Join(dir, "settings.json"), `{"activeProfileID":"p1","disableExternalController":true,"logLevel":0}`)
	if err := client.RefreshLogLevel(); err != nil {
		t.Fatalf("RefreshLogLevel: %v", err)
	}
	if got := GetRecordingLogLevel(); got != int(log.DEBUG) {
		t.Fatalf("GetRecordingLogLevel = %d, want DEBUG (%d)", got, log.DEBUG)
	}
	const sentinelLog = "e2e-ipc-debug-sentinel"
	log.Debugln(sentinelLog)
	deadline := time.After(5 * time.Second)
	for {
		select {
		case frame := <-delegate.logs:
			if strings.Contains(frame.msg, sentinelLog) {
				if frame.level != int(log.DEBUG) || frame.ts <= 0 {
					t.Fatalf("unexpected log frame metadata: %+v", frame)
				}
				goto logVerified
			}
		case <-deadline:
			t.Fatalf("timed out waiting for streamed debug log %q", sentinelLog)
		}
	}
logVerified:

	// 5. Generate real proxied traffic + verify ControllerRequest endpoints and traffic counters.
	proxyURL, _ := url.Parse("http://" + proxyAddr)
	httpClient := &http.Client{
		Transport: &http.Transport{Proxy: http.ProxyURL(proxyURL)},
		Timeout:   5 * time.Second,
	}
	for range 2 {
		resp, err := httpClient.Get(fmt.Sprintf("http://traffic.e2e.test:%d/data", upstreamPort))
		if err != nil {
			t.Fatalf("proxied GET failed: %v", err)
		}
		got, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		if string(got) != upstreamBody {
			t.Fatalf("proxied body length = %d, want %d", len(got), len(upstreamBody))
		}
	}
	httpClient.CloseIdleConnections()

	// Wait for status stream to reflect real transferred bytes.
	trafficDeadline := time.After(5 * time.Second)
	for {
		select {
		case st := <-delegate.status:
			if st.DownTotal >= int64(len(upstreamBody)) && st.UpTotal > 0 {
				goto trafficVerified
			}
		case <-trafficDeadline:
			t.Fatalf("status stream did not observe proxied traffic; TrafficNow=%+v", TrafficNow())
		}
	}
trafficVerified:

	// Exercise real Unix controller REST API + native virtual endpoints via ControllerRequest IPC.
	ctrlReq := func(method, path string, body []byte) *ControllerResponse {
		t.Helper()
		deadline := time.Now().Add(5 * time.Second)
		for {
			resp, err := client.ControllerRequest(method, path, "application/json", body, 5000)
			if err == nil {
				return resp
			}
			if time.Now().After(deadline) {
				t.Fatalf("ControllerRequest %s %s: %v", method, path, err)
			}
			time.Sleep(20 * time.Millisecond)
		}
	}

	proxiesResp := ctrlReq("GET", "/proxies", nil)
	if proxiesResp.Status != http.StatusOK || !strings.Contains(string(proxiesResp.Body), "MainGroup") {
		t.Fatalf("GET /proxies unexpected: status=%d body=%s", proxiesResp.Status, proxiesResp.Body)
	}
	connsResp := ctrlReq("GET", "/connections", nil)
	if connsResp.Status != http.StatusOK || !json.Valid(connsResp.Body) {
		t.Fatalf("GET /connections unexpected: status=%d body=%s", connsResp.Status, connsResp.Body)
	}
	appliedResp := ctrlReq("GET", "/proxycat/applied-profile", nil)
	if appliedResp.Status != http.StatusOK || string(appliedResp.Body) != "p1" {
		t.Fatalf("applied-profile = %q (%d), want p1", appliedResp.Body, appliedResp.Status)
	}
	dnsResp := ctrlReq("POST", "/proxycat/dns-mapping", []byte("198.18.0.10"))
	if dnsResp.Status != http.StatusOK || !json.Valid(dnsResp.Body) {
		t.Fatalf("dns-mapping unexpected: status=%d body=%s", dnsResp.Status, dnsResp.Body)
	}
	membersResp := ctrlReq("POST", "/proxycat/group-members", []byte(`["DIRECT"]`))
	if membersResp.Status != http.StatusOK || !strings.Contains(string(membersResp.Body), "MainGroup") {
		t.Fatalf("group-members unexpected: status=%d body=%s", membersResp.Status, membersResp.Body)
	}

	// 6. Script jobs & notification tap over IPC.
	jobs := e2eCommandJobs(t, client)
	findJob := func(rawName string) scriptjob.Info {
		t.Helper()
		for _, j := range jobs {
			if j.RawName == rawName || j.Name == rawName {
				return j
			}
		}
		t.Fatalf("script job %q not found in %+v", rawName, jobs)
		return scriptjob.Info{}
	}

	echoJob := findJob("echo-job")
	echoRes, err := client.RunScriptJob(echoJob.Name, echoJob.ID, "hello-ipc")
	if err != nil || echoRes.Unavailable || echoRes.Output != "job-ran:hello-ipc" {
		t.Fatalf("RunScriptJob(echo-job) = %+v, %v", echoRes, err)
	}

	panelJob := findJob("PanelDraw")
	panelRes, err := client.RunScriptJob(panelJob.Name, panelJob.ID, "auto-interval")
	if err != nil || panelRes.Unavailable || !strings.Contains(panelRes.Output, "panel:auto-interval") {
		t.Fatalf("RunScriptJob(PanelDraw) = %+v, %v", panelRes, err)
	}

	notifyJob := findJob("NotifyJob")
	notifyRes, err := client.RunScriptJob(notifyJob.Name, notifyJob.ID, "edge-1")
	if err != nil || notifyRes.Unavailable || notifyRes.Output != "notified:edge-1" {
		t.Fatalf("RunScriptJob(NotifyJob) = %+v, %v", notifyRes, err)
	}
	note := waitForNotice(t, notifier.notices, func(n scriptNotice) bool { return n.Title == "IPC Notice" }, "IPC Notice")
	if note.Token == "" || note.Body != "Trigger:edge-1" {
		t.Fatalf("unexpected rich notification: %+v", note)
	}

	// Tap receipt executes the module's notification event handler once.
	if err := client.HandleNotificationTap(note.Token); err != nil {
		t.Fatalf("HandleNotificationTap: %v", err)
	}
	ack := waitForNotice(t, notifier.notices, func(n scriptNotice) bool { return n.Title == "TapAck" }, "TapAck")
	if ack.Body != "tapped:notification" {
		t.Fatalf("unexpected tap acknowledgement: %+v", ack)
	}
	// Replaying the spent receipt must not error and must not trigger another run.
	if err := client.HandleNotificationTap(note.Token); err != nil {
		t.Fatalf("replay HandleNotificationTap: %v", err)
	}

	missingRes, err := client.RunScriptJob("nonexistent", "bad-id", "")
	if err != nil || !missingRes.Unavailable {
		t.Fatalf("expected Unavailable=true for missing job, got %+v (%v)", missingRes, err)
	}

	// 7. Hot-reload active profile over IPC and verify new profile + reload event.
	writeTunnelTestFile(t, filepath.Join(dir, "settings.json"), `{"activeProfileID":"p2","disableExternalController":true,"logLevel":0}`)
	if err := client.Reload(); err != nil {
		t.Fatalf("CommandClient.Reload: %v", err)
	}
	waitForNotice(t, notifier.notices, func(n scriptNotice) bool { return n.Title == "ReloadAck" && n.Body == "reloaded-event" }, "ReloadAck")
	if got := ctrlReq("GET", "/proxycat/applied-profile", nil); string(got.Body) != "p2" {
		t.Fatalf("applied-profile after Reload = %q, want p2", got.Body)
	}
	if got := ctrlReq("GET", "/proxies", nil); !strings.Contains(string(got.Body), "ReloadedGroup") {
		t.Fatalf("GET /proxies after Reload missing ReloadedGroup: %s", got.Body)
	}

	// 8. Clean client close, server shutdown during active secondary stream, and artifact checks.
	client.Close()
	select {
	case msg := <-delegate.disconnected:
		if msg != "" {
			t.Fatalf("expected empty disconnect message on Close, got %q", msg)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for client OnDisconnected")
	}

	secondDelegate := newE2ECommandDelegate()
	secondClient := NewCommandClient(secondDelegate, &CommandClientConfig{
		SubscribeStatus:  true,
		StatusIntervalMs: 100,
	})
	if err := secondClient.Connect(commandSock); err != nil {
		t.Fatalf("second client connect: %v", err)
	}
	select {
	case <-secondDelegate.connected:
	case <-time.After(3 * time.Second):
		t.Fatal("second client did not connect")
	}

	Stop()
	StopTrafficAnalysis()
	select {
	case <-secondDelegate.disconnected:
	case <-time.After(3 * time.Second):
		t.Fatal("second client did not receive OnDisconnected after Stop")
	}
	secondClient.Close()

	// Command socket must no longer accept connections after Stop.
	if conn, err := net.DialTimeout("unix", commandSock, 200*time.Millisecond); err == nil {
		_ = conn.Close()
		t.Fatal("command Unix socket still accepted connections after Stop")
	}

	// Session log file must be cleanly finalized and traffic archive must contain today's JSON file.
	logData, err := os.ReadFile(logPath)
	if err != nil || !strings.Contains(string(logData), sentinelLog) || !strings.Contains(string(logData), "=== mihomo session ended") {
		t.Fatalf("session log incomplete (%v): %s", err, logData)
	}
	trafficFiles, err := os.ReadDir(trafficDir)
	if err != nil {
		t.Fatalf("read traffic dir: %v", err)
	}
	hasDailyArchive := false
	for _, entry := range trafficFiles {
		if strings.HasSuffix(entry.Name(), ".json") && entry.Name() != "policy.json" {
			hasDailyArchive = true
			break
		}
	}
	if !hasDailyArchive {
		t.Fatalf("expected daily traffic archive JSON in %s, got %v", trafficDir, trafficFiles)
	}
}

func TestE2ECommandIPCStashPanelReload(t *testing.T) {
	profile := tunnelTestSession(t)
	if profile == "" {
		return
	}
	path := filepath.Join(filepath.Dir(profile), "modules.json")
	SetModuleFilePath(path)
	const scriptURL = "https://assets.e2e.test/traffic.js"
	const script = `$done({title: JSON.parse($argument).label, content: $trigger});`
	module := moduleInput{
		ID:      "ed645c60-4921-4011-8c08-442b7dc80135",
		Enabled: true,
		Source: `name: Traffic
arguments: {unit: KiB}
http:
  force-http-engine: [reader.e2e.test]
  url-rewrite: ['^http://reader\.e2e\.test/promo - reject']
tiles:
  - {name: incoming, title: Download, argument: '{"label":"Down ${args.unit}"}'}
  - {name: outgoing, title: Upload, argument: '{"label":"Up ${args.unit}"}'}
  - {name: note, title: Static}
script-providers:
  incoming: {url: https://assets.e2e.test/traffic.js}
  outgoing: {url: https://assets.e2e.test/traffic.js}`,
	}

	// A catalog saved before tile support has no cached panel script.
	writeE2EModuleCatalog(t, path, module)
	if err := Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(Stop)
	client := connectTestCommandClient(t, testSocketDir(t))
	if jobs := e2eCommandJobs(t, client); len(jobs) != 0 {
		t.Fatalf("uncached tiles registered jobs: %+v", jobs)
	}
	reload := func() {
		t.Helper()
		writeE2EModuleCatalog(t, path, module)
		if err := client.Reload(); err != nil {
			t.Fatal(err)
		}
	}
	checkPanels := func(jobs []scriptjob.Info, unit string) {
		t.Helper()
		if len(jobs) != 2 {
			t.Fatalf("expected two panel jobs, got %+v", jobs)
		}
		for i, tc := range []struct{ name, label, trigger string }{
			{"incoming", "Down", "button"},
			{"outgoing", "Up", "auto-interval"},
		} {
			job := jobs[i]
			if job.ModuleID != module.ID || job.Kind != "panel" || job.RawName != tc.name || job.ID == "" {
				t.Fatalf("unexpected panel metadata: %+v", job)
			}
			reply, err := client.RunScriptJob(job.Name, job.ID, tc.trigger)
			if err != nil || reply.Unavailable {
				t.Fatalf("run %s: %+v, %v", job.Name, reply, err)
			}
			var panel struct{ Title, Content string }
			if err := json.Unmarshal([]byte(reply.Output), &panel); err != nil || panel.Title != tc.label+" "+unit || panel.Content != tc.trigger {
				t.Fatalf("unexpected output from %s: %q (%v)", job.Name, reply.Output, err)
			}
		}
	}

	module.Scripts = map[string]string{scriptURL: script}
	reload()
	original := e2eCommandJobs(t, client)
	checkPanels(original, "KiB")

	// A rejected refresh must leave the current jobs callable by their IDs.
	module.Scripts[scriptURL] = "$done("
	writeE2EModuleCatalog(t, path, module)
	if err := client.Reload(); err == nil || !strings.Contains(err.Error(), "invalid JavaScript") {
		t.Fatalf("expected panel script compilation error, got %v", err)
	}
	checkPanels(original, "KiB")

	checkUnavailable := func() {
		t.Helper()
		for _, old := range original {
			if reply, err := client.RunScriptJob(old.Name, old.ID, "button"); err != nil || !reply.Unavailable {
				t.Fatalf("superseded job %s: %+v, %v", old.Name, reply, err)
			}
		}
	}
	module.Scripts[scriptURL] = script
	module.Enabled = false
	reload()
	if jobs := e2eCommandJobs(t, client); len(jobs) != 0 {
		t.Fatalf("disabled module retained jobs: %+v", jobs)
	}
	checkUnavailable()

	// The names exist again, but stale UI actions must not run the new jobs.
	module.Enabled = true
	module.Values = map[string]string{"unit": "MiB"}
	reload()
	refreshed := e2eCommandJobs(t, client)
	checkPanels(refreshed, "MiB")
	for i, job := range refreshed {
		if job.Name != original[i].Name || job.ID == original[i].ID {
			t.Fatalf("reload should keep the name and replace the job ID: %+v -> %+v", original[i], job)
		}
	}
	checkUnavailable()
}

func TestE2ECommandIPCReconnectAndZeroGoroutineLeak(t *testing.T) {
	dir := testSocketDir(t)
	socketPath := filepath.Join(dir, "command.sock")

	runCycle := func(serverStopsFirst bool) {
		t.Helper()
		if err := StartCommandServer(socketPath); err != nil {
			t.Fatalf("StartCommandServer: %v", err)
		}
		// Second StartCommandServer must be an idempotent no-op.
		if err := StartCommandServer(socketPath); err != nil {
			t.Fatalf("idempotent StartCommandServer: %v", err)
		}

		const clients = 2
		var wg sync.WaitGroup
		cs := make([]*CommandClient, clients)
		ds := make([]*e2eCommandDelegate, clients)
		for i := range clients {
			ds[i] = newE2ECommandDelegate()
			cs[i] = NewCommandClient(ds[i], &CommandClientConfig{
				SubscribeStatus:  true,
				SubscribeLogs:    true,
				StatusIntervalMs: 100,
			})
			if err := cs[i].Connect(socketPath); err != nil {
				t.Fatalf("client %d connect: %v", i, err)
			}
			select {
			case <-ds[i].connected:
			case <-time.After(3 * time.Second):
				t.Fatalf("client %d did not connect", i)
			}
		}

		if serverStopsFirst {
			StopCommandServer()
			for i := range clients {
				select {
				case <-ds[i].disconnected:
				case <-time.After(3 * time.Second):
					t.Fatalf("client %d did not observe server stop", i)
				}
			}
		}

		for i := range clients {
			wg.Add(1)
			go func(idx int) {
				defer wg.Done()
				cs[idx].Close()
				cs[idx].Close() // idempotent
			}(i)
		}
		wg.Wait()
		StopCommandServer()
		StopCommandServer() // idempotent
	}

	// Warm up one cycle so one-time runtime/gRPC worker pools settle before taking baseline.
	runCycle(false)
	runtime.GC()
	time.Sleep(150 * time.Millisecond)
	baseline := runtime.NumGoroutine()

	for i := range 3 {
		runCycle(i%2 == 1)
	}

	if conn, err := net.DialTimeout("unix", socketPath, 200*time.Millisecond); err == nil {
		_ = conn.Close()
		t.Fatal("command Unix socket still open after StopCommandServer")
	}

	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		runtime.GC()
		if runtime.NumGoroutine() <= baseline+2 {
			return
		}
		time.Sleep(50 * time.Millisecond)
	}
	t.Fatalf("goroutine leak after repeated CommandServer/CommandClient cycles: baseline=%d current=%d",
		baseline, runtime.NumGoroutine())
}
