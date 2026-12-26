package libmihomo

import (
	"context"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/metacubex/mihomo/listener"
	"github.com/metacubex/mihomo/tunnel"
	"google.golang.org/grpc"

	pb "github.com/proxycat/libmihomo/proto/command"
)

func tunnelTestSession(t *testing.T) string {
	t.Helper()
	const child = "PROXYCAT_TUNNEL_TEST_DIR"
	dir := os.Getenv(child)
	if dir == "" {
		// Core startup updates package-wide listeners and caches.
		ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
		defer cancel()
		cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^"+t.Name()+"$")
		cmd.Env = append(os.Environ(), child+"="+t.TempDir(), "SKIP_SYSTEM_IPV6_CHECK=true")
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("tunnel session: %v\n%s", err, out)
		}
		return ""
	}
	SetHomeDir(dir)
	SetProfilesDir(dir)
	SetMemoryLimit(256 << 20)
	SetRuntimeSettingsPath(filepath.Join(dir, "settings.json"))
	SetProfileIndexPath(filepath.Join(dir, "index.json"))
	writeTunnelTestFile(t, settingsPath.Load(), `{"activeProfileID":"p","disableExternalController":true}`)
	writeTunnelTestFile(t, profileIndexPath.Load(), `[{"id":"p","fileName":"profile.yaml"}]`)
	path := filepath.Join(dir, "profile.yaml")
	writeTunnelTestFile(t, path, "rules: ['MATCH,DIRECT']\n")
	return path
}

func writeTunnelTestFile(t *testing.T, path, contents string) {
	t.Helper()
	if err := os.WriteFile(path, []byte(contents), 0600); err != nil {
		t.Fatal(err)
	}
}

func TestMixedPortAccessPolicyReload(t *testing.T) {
	profile := tunnelTestSession(t)
	if profile == "" {
		return
	}
	origin := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	defer origin.Close()
	port := reserveLoopbackPort(t)
	addr := fmt.Sprintf("127.0.0.1:%d", port)
	writeTunnelTestFile(t, profile, fmt.Sprintf(`mixed-port: %d
allow-lan: false
lan-allowed-ips: [127.0.0.1/32]
authentication: ['reader:fixture']
rules: ['IP-CIDR,127.0.0.1/32,DIRECT,no-resolve', 'MATCH,REJECT']
`, port))
	dir := testSocketDir(t)
	SetControllerSocketPath(filepath.Join(dir, "controller.sock"))
	if err := Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(Stop)
	client := connectTestCommandClient(t, dir)
	patch := func(body string) {
		t.Helper()
		res, err := client.ControllerRequest("PATCH", "/configs", "application/json", []byte(body), 3000)
		if err != nil || res.Status != http.StatusNoContent {
			t.Fatalf("patch %s: %v, %v", body, res, err)
		}
	}
	proxy := &http.Client{
		Transport: &http.Transport{
			Proxy:             http.ProxyURL(&url.URL{Scheme: "http", Host: addr}),
			DisableKeepAlives: true,
		},
		Timeout: 3 * time.Second,
	}
	check := func(want int) {
		t.Helper()
		resp, err := proxy.Get(origin.URL)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		if resp.StatusCode != want {
			t.Fatalf("mixed-port response = %d, want %d", resp.StatusCode, want)
		}
	}
	check(http.StatusProxyAuthRequired)
	patch(`{"skip-auth-prefixes":["127.0.0.1/32"]}`)
	check(http.StatusNoContent)

	// An address ban takes priority even for an exempt address. The
	// listener must close this connection before reading any request.
	patch(`{"lan-disallowed-ips":["127.0.0.1/32"]}`)
	conn, err := net.DialTimeout("tcp", addr, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if err := conn.SetReadDeadline(time.Now().Add(2 * time.Second)); err != nil {
		t.Fatal(err)
	}
	if _, err := conn.Read(make([]byte, 1)); err != io.EOF {
		t.Fatalf("expected immediate close for a denied address, got %v", err)
	}

	// Clearing only the deny list retains the exemption. A full reload
	// replaces all three lists, including the omitted exemption list.
	patch(`{"lan-disallowed-ips":[]}`)
	check(http.StatusNoContent)
	if err := Reload(); err != nil {
		t.Fatal(err)
	}
	check(http.StatusProxyAuthRequired)
}

type drainingCommandListener struct {
	net.Listener
	draining chan struct{}
	once     sync.Once
}

func (l *drainingCommandListener) Close() error {
	l.once.Do(func() { close(l.draining) })
	return l.Listener.Close()
}

type drainingReloadService struct {
	commandServiceImpl
	entered   chan struct{}
	draining  <-chan struct{}
	release   <-chan struct{}
	reloadErr chan error
}

func (s *drainingReloadService) Reload(ctx context.Context, req *pb.ReloadRequest) (*pb.ReloadResponse, error) {
	close(s.entered)
	<-s.draining
	<-s.release
	response, err := s.commandServiceImpl.Reload(ctx, req)
	s.reloadErr <- err
	return response, err
}

func TestStopDrainsPendingReload(t *testing.T) {
	if tunnelTestSession(t) == "" {
		return
	}
	if err := Start(); err != nil {
		t.Fatal(err)
	}
	dir := testSocketDir(t)
	socket := filepath.Join(dir, "command.sock")
	unixListener, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	l := &drainingCommandListener{Listener: unixListener, draining: make(chan struct{})}
	release := make(chan struct{})
	service := drainingReloadService{
		entered: make(chan struct{}), draining: l.draining, release: release,
		reloadErr: make(chan error, 1),
	}
	server := grpc.NewServer()
	pb.RegisterCommandServer(server, &service)
	cmdSrv.Store(&commandServer{listener: l, grpcServer: server})
	go server.Serve(l)
	client := NewCommandClient(nil, nil)
	if err := client.Connect(socket); err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	go client.Reload()
	select {
	case <-service.entered:
	case <-time.After(2 * time.Second):
		t.Fatal("reload RPC did not enter")
	}
	stopped := make(chan struct{})
	go func() {
		Stop()
		close(stopped)
	}()
	select {
	case <-l.draining:
		close(release)
	case <-time.After(2 * time.Second):
		t.Fatal("command server did not begin shutdown")
	}
	select {
	case <-stopped:
	case <-time.After(2 * time.Second):
		t.Fatal("Stop blocked on the pending reload RPC")
	}
	if err := <-service.reloadErr; err == nil || !strings.Contains(err.Error(), errMihomoNotStarted.Error()) {
		t.Fatalf("reload during shutdown: %v", err)
	}
}

func TestValidateTunDNSSettings(t *testing.T) {
	for _, data := range []string{
		"tun: {dns-mode: typo}",
		"tun: {dns-hijack: ['missing-port']}",
	} {
		if err := Validate([]byte(data)); err == nil {
			t.Errorf("accepted invalid TUN settings %q", data)
		}
	}
	if err := Validate([]byte("tun: {dns-mode: hijack, dns-hijack: ['udp://any:53', 'tcp://[::]:53']}")); err != nil {
		t.Errorf("rejected supported TUN settings: %v", err)
	}
}

func TestApplyControllerPolicyClearsExternalUIAutoDownload(t *testing.T) {
	dir := t.TempDir()
	prevHome := homeDir.Load()
	SetHomeDir(dir)
	t.Cleanup(func() { SetHomeDir(prevHome) })

	const sampleYAML = `
external-ui: custom-ui
external-ui-name: metacubexd
external-ui-url: https://example.invalid/ui.zip
rules: ['MATCH,DIRECT']
`
	for _, disabled := range []bool{false, true} {
		settings := defaultSettings()
		settings.DisableExternalController = disabled
		cfg, err := prepareConfig([]byte(sampleYAML), settings)
		if err != nil {
			t.Fatalf("disabled=%t: prepareConfig: %v", disabled, err)
		}
		if cfg.Controller.ExternalUIName != "" {
			t.Errorf("disabled=%t: ExternalUIName = %q, want empty", disabled, cfg.Controller.ExternalUIName)
		}
		if cfg.Controller.ExternalUIURL != "" {
			t.Errorf("disabled=%t: ExternalUIURL = %q, want empty", disabled, cfg.Controller.ExternalUIURL)
		}
		if disabled && cfg.Controller.ExternalUI != "" {
			t.Errorf("disabled=true: ExternalUI = %q, want empty", cfg.Controller.ExternalUI)
		}
		if !disabled && cfg.Controller.ExternalUI != "ui" {
			t.Errorf("disabled=false: ExternalUI = %q, want ui", cfg.Controller.ExternalUI)
		}
	}
}

func TestStartFailsWhenTunCannotInitialize(t *testing.T) {
	if tunnelTestSession(t) == "" {
		return
	}
	if err := SetTunFd(math.MaxInt32); err != nil {
		t.Fatal(err)
	}
	if err := Start(); err == nil || !strings.Contains(err.Error(), "TUN") {
		t.Fatalf("Start with invalid TUN descriptor returned %v", err)
	}
	if started.Load() || listener.GetTunConf().Enable || cmdSrv.Load() != nil || tunnelSockets != nil {
		t.Fatal("failed startup published a running session")
	}
	if err := Reload(); !errors.Is(err, errMihomoNotStarted) {
		t.Fatalf("reload after failed startup: %v", err)
	}
	if err := Start(); err != nil {
		t.Fatalf("restart after failed initialization: %v", err)
	}
	Stop()
}

func TestTunnelReloadPreservesExtensionTun(t *testing.T) {
	profile := tunnelTestSession(t)
	if profile == "" {
		return
	}
	dir := testSocketDir(t)
	SetControllerSocketPath(filepath.Join(dir, "controller.sock"))
	if err := Start(); err != nil {
		t.Fatal(err)
	}
	defer Stop()
	// Record the settings of a running extension-owned TUN without
	// opening an actual utun in the test process.
	pendingFd = 42
	initialYAML := "tun: {dns-hijack: ['any:53', '192.0.2.1:53']}\nrules: ['MATCH,DIRECT']\n"
	initial, err := prepareConfig([]byte(initialYAML), defaultSettings())
	if err != nil {
		t.Fatal(err)
	}
	oldTun := initial.General.Tun
	oldTun.Sort()
	activeTun = &oldTun
	listener.LastTunConf = oldTun

	// A changed setting must be rejected before the old fd is touched.
	writeTunnelTestFile(t, profile, "tun: {dns-hijack: ['192.0.2.2:53']}\nrules: ['MATCH,REJECT']\n")
	if err := Reload(); !errors.Is(err, errTunNeedsReconnect) {
		t.Fatalf("reload after a TUN change: %v", err)
	}
	checkRules := func(adapter string) {
		t.Helper()
		if rules := tunnel.Rules(); len(rules) != 1 || rules[0].Adapter() != adapter {
			t.Fatalf("live rules = %v, want MATCH,%s", rules, adapter)
		}
		if current := listener.GetTunConf(); !current.Equal(oldTun) {
			t.Fatalf("live TUN = %+v, want %+v", current, oldTun)
		}
	}
	checkRules("DIRECT")
	// Mihomo sorts DNS hijack addresses before comparing TUN settings.
	writeTunnelTestFile(t, profile, "tun: {dns-hijack: ['192.0.2.1:53', 'any:53']}\nrules: ['MATCH,REJECT']\n")
	if err := Reload(); err != nil {
		t.Fatalf("reload after reordering DNS hijack addresses: %v", err)
	}
	checkRules("REJECT")

	// A matching extension with default DNS hijacking accepts ordinary
	// controller profiles that omit the entire tun section.
	ordinary, err := prepareConfig([]byte("rules: ['MATCH,REJECT']\n"), defaultSettings())
	if err != nil {
		t.Fatal(err)
	}
	oldTun = ordinary.General.Tun
	oldTun.Sort()
	listener.LastTunConf = oldTun
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	controllerReload := func(payload string, want int) {
		t.Helper()
		req := &pb.ControllerRequestRequest{
			Method: "PUT", Path: "/configs?force=true", ContentType: "application/json", Body: []byte(payload),
		}
		for {
			resp, err := doControllerRequest(ctx, req)
			if err == nil {
				if int(resp.Status) != want {
					t.Fatalf("controller status %d, want %d: %s", resp.Status, want, resp.Body)
				}
				return
			}
			select {
			case <-ctx.Done():
				t.Fatal(err)
			case <-time.After(10 * time.Millisecond):
			}
		}
	}
	controllerReload(`{"payload":"rules: ['MATCH,DIRECT']"}`, http.StatusNoContent)
	checkRules("DIRECT")
	controllerReload(`{"payload":"tun: {dns-hijack: ['192.0.2.2:53']}\nrules: ['MATCH,REJECT']"}`, http.StatusConflict)
	checkRules("DIRECT")
	Stop()
	if listener.GetTunConf().Enable || activeTun != nil {
		t.Fatal("Stop retained TUN settings for the previous fd")
	}
}
