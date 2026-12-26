package libmihomo

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/rewrite"
)

func runE2EChildProcess(t *testing.T, envKey string) string {
	t.Helper()
	if dir := os.Getenv(envKey); dir != "" {
		return dir
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^"+t.Name()+"$", "-test.v")
	cmd.Env = append(os.Environ(), envKey+"="+t.TempDir(), "SKIP_SYSTEM_IPV6_CHECK=true")
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("E2E subprocess %s failed: %v\n%s", t.Name(), err, out)
	}
	return ""
}

func reserveLoopbackPort(t *testing.T) int {
	t.Helper()
	for range 32 {
		tcp, err := net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatalf("reserve loopback tcp port: %v", err)
		}
		port := tcp.Addr().(*net.TCPAddr).Port
		udp, err := net.ListenPacket("udp", fmt.Sprintf("127.0.0.1:%d", port))
		_ = tcp.Close()
		if err == nil {
			_ = udp.Close()
			return port
		}
	}
	t.Fatal("could not reserve a free TCP+UDP loopback port")
	return 0
}

func waitForTCPReady(t *testing.T, addr string, timeout time.Duration) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		conn, err := net.DialTimeout("tcp", addr, 100*time.Millisecond)
		if err == nil {
			_ = conn.Close()
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for TCP listener %s", addr)
}

func newLocalTestTLSServer(t *testing.T, host string, handler http.Handler) (*httptest.Server, string) {
	t.Helper()
	caKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	caTmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "E2E Local Upstream CA"},
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().Add(24 * time.Hour),
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
		BasicConstraintsValid: true,
		IsCA:                  true,
	}
	caDER, err := x509.CreateCertificate(rand.Reader, caTmpl, caTmpl, &caKey.PublicKey, caKey)
	if err != nil {
		t.Fatal(err)
	}
	caCert, err := x509.ParseCertificate(caDER)
	if err != nil {
		t.Fatal(err)
	}

	leafKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	leafTmpl := &x509.Certificate{
		SerialNumber: big.NewInt(2),
		Subject:      pkix.Name{CommonName: host},
		DNSNames:     []string{host},
		IPAddresses:  []net.IP{net.IPv4(127, 0, 0, 1)},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(24 * time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	leafDER, err := x509.CreateCertificate(rand.Reader, leafTmpl, caCert, &leafKey.PublicKey, caKey)
	if err != nil {
		t.Fatal(err)
	}

	srv := httptest.NewUnstartedServer(handler)
	srv.TLS = &tls.Config{
		Certificates: []tls.Certificate{{
			Certificate: [][]byte{leafDER, caDER},
			PrivateKey:  leafKey,
		}},
	}
	srv.StartTLS()
	t.Cleanup(srv.Close)

	caPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: caDER})
	return srv, string(caPEM)
}

func indentYAMLBlock(s, prefix string) string {
	lines := strings.Split(strings.TrimSpace(s), "\n")
	for i, line := range lines {
		lines[i] = prefix + line
	}
	return strings.Join(lines, "\n")
}

func TestE2EMitmModuleRuntimeHTTPAndHTTPSPipeline(t *testing.T) {
	dir := runE2EChildProcess(t, "PROXYCAT_E2E_MITM_DIR")
	if dir == "" {
		return
	}

	// 1. Start real local HTTP and HTTPS upstream test servers.
	var httpsHits atomic.Int32
	httpsSrv, upstreamCAPEM := newLocalTestTLSServer(t, "secure.e2e.test", http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		httpsHits.Add(1)
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ad":         true,
			"path":       r.URL.Path,
			"seenHeader": r.Header.Get("X-Module-Injected"),
		})
	}))
	httpsPort := httpsSrv.Listener.Addr().(*net.TCPAddr).Port

	httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/plain")
		_, _ = w.Write([]byte("hello origin"))
	}))
	defer httpSrv.Close()
	httpPort := httpSrv.Listener.Addr().(*net.TCPAddr).Port

	// 2. Configure isolated runtime directories and generate + verify the MITM Root CA.
	logDir := filepath.Join(dir, "logs")
	captureDir := filepath.Join(logDir, "MITM")
	if err := os.MkdirAll(captureDir, 0o700); err != nil {
		t.Fatal(err)
	}
	SetHomeDir(dir)
	SetProfilesDir(dir)
	SetMemoryLimit(256 << 20)
	SetLogFileDir(logDir)
	SetRuntimeSettingsPath(filepath.Join(dir, "settings.json"))
	SetProfileIndexPath(filepath.Join(dir, "index.json"))
	SetModuleFilePath(filepath.Join(dir, "modules.json"))

	caPath, err := EnsureMitmCertificate()
	if err != nil {
		t.Fatalf("EnsureMitmCertificate: %v", err)
	}
	mitmCAPEM, err := os.ReadFile(caPath)
	if err != nil {
		t.Fatalf("read MITM CA: %v", err)
	}
	mitmPool := x509.NewCertPool()
	if !mitmPool.AppendCertsFromPEM(mitmCAPEM) {
		t.Fatal("failed to parse generated MITM root CA")
	}

	// Verify MitmTrustProbePEM signs a valid leaf chain under the MITM CA.
	probePEM, err := MitmTrustProbePEM("secure.e2e.test")
	if err != nil {
		t.Fatalf("MitmTrustProbePEM: %v", err)
	}
	block, _ := pem.Decode(probePEM)
	if block == nil {
		t.Fatal("MitmTrustProbePEM returned no PEM block")
	}
	probeLeaf, err := x509.ParseCertificate(block.Bytes)
	if err != nil {
		t.Fatalf("parse trust probe leaf: %v", err)
	}
	if _, err := probeLeaf.Verify(x509.VerifyOptions{DNSName: "secure.e2e.test", Roots: mitmPool}); err != nil {
		t.Fatalf("verify trust probe against MITM CA: %v", err)
	}

	// 3. Build real external (Surge) + native (ProxyCat) modules, preview via CompileModule & DebugModule.
	const scriptURL = "https://modules.e2e.test/strip-ad.js"
	const stripAdScript = `
const data = JSON.parse($response.body);
delete data.ad;
data.rewrittenBy = "module-js";
const headers = Object.assign({}, $response.headers, {"X-JS-Rewritten": "yes"});
$done({body: JSON.stringify(data), headers});
`
	surgeModule := moduleInput{
		ID:           "mod-https-e2e",
		Enabled:      true,
		NetworkHosts: []string{"secure.e2e.test"},
		Source: fmt.Sprintf(`#!name=HTTPS E2E Module
#!desc=Header, local reply, and JS response rewrite
[MITM]
hostname = secure.e2e.test:%d
[Header Rewrite]
http-request ^https://secure\.e2e\.test:\d+/api/ header-add X-Module-Injected proxycat-e2e
[Map Local]
^https://secure\.e2e\.test:\d+/mock$ data-type=text, data="mocked-offline", status-code=201
[Script]
StripAd = type=http-response,pattern=^https://secure\.e2e\.test:\d+/api/data$,requires-body=1,script-path=%s
`, httpsPort, scriptURL),
		Scripts: map[string]string{scriptURL: stripAdScript},
	}

	nativeModule := moduleInput{
		ID:      "mod-http-native-e2e",
		Enabled: true,
		Values:  map[string]string{"badge": "e2e-v2"},
		Source: fmt.Sprintf(`name: Plain HTTP E2E Module
parameters:
  - key: badge
    kind: text
    default: default
mitm:
  enable: true
  domain:
    - plain.e2e.test
  ports:
    - %d
  rules:
    - url: '^http://plain\.e2e\.test:\d+/text$'
      action: response-body
      old: origin
      new: '{{badge}}'
`, httpPort),
	}

	// Offline preview + offline debugger must succeed before loading into the live core.
	previewInput, _ := json.Marshal(surgeModule)
	var preview moduleOutput
	if err := json.Unmarshal([]byte(CompileModule(string(previewInput))), &preview); err != nil || preview.Error != "" || preview.ScopeKey == "" || preview.Impact == nil {
		t.Fatalf("CompileModule(surgeModule) failed: %+v (%v)", preview, err)
	}
	debugReq, _ := json.Marshal(map[string]any{
		"module": surgeModule,
		"sample": moduleDebugSample{
			URL:             fmt.Sprintf("https://secure.e2e.test:%d/api/data", httpsPort),
			Method:          "GET",
			Status:          200,
			ResponseHeaders: "Content-Type: application/json",
			ResponseBody:    `{"ad":true,"status":"ok"}`,
		},
	})
	var debugOut moduleDebugResult
	if err := json.Unmarshal([]byte(DebugModule(string(debugReq))), &debugOut); err != nil || debugOut.Error != "" || !debugOut.InScope || len(debugOut.Matches) == 0 {
		t.Fatalf("DebugModule failed: %+v (%v)", debugOut, err)
	}
	if !strings.Contains(debugOut.After.Response.Body, `"rewrittenBy":"module-js"`) || strings.Contains(debugOut.After.Response.Body, `"ad"`) {
		t.Fatalf("DebugModule did not rewrite response body: %s", debugOut.After.Response.Body)
	}

	catalogBytes, _ := json.Marshal([]moduleInput{surgeModule, nativeModule})
	if err := ValidateModuleRoutes(catalogBytes); err != nil {
		t.Fatalf("ValidateModuleRoutes: %v", err)
	}
	writeTunnelTestFile(t, filepath.Join(dir, "modules.json"), string(catalogBytes))

	// 4. Write profile with real mixed-port, local hosts, and upstream CA trust, then start core + capture.
	mixedPort := reserveLoopbackPort(t)
	profileYAML := fmt.Sprintf(`mixed-port: %d
bind-address: 127.0.0.1
use-hosts: true
hosts:
  secure.e2e.test: 127.0.0.1
  plain.e2e.test: 127.0.0.1
tls:
  custom-certifactes:
    - |
%s
rules:
  - MATCH,DIRECT
`, mixedPort, indentYAMLBlock(upstreamCAPEM, "      "))

	writeTunnelTestFile(t, filepath.Join(dir, "settings.json"), `{"activeProfileID":"mitm-e2e","disableExternalController":true,"logLevel":1}`)
	writeTunnelTestFile(t, filepath.Join(dir, "index.json"), `[{"id":"mitm-e2e","fileName":"profile.yaml"}]`)
	writeTunnelTestFile(t, filepath.Join(dir, "profile.yaml"), profileYAML)

	logPath, err := StartLogFileWithCapture()
	if err != nil {
		t.Fatalf("StartLogFileWithCapture: %v", err)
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

	proxyURL, _ := url.Parse("http://" + proxyAddr)
	transport := &http.Transport{
		Proxy:           http.ProxyURL(proxyURL),
		TLSClientConfig: &tls.Config{RootCAs: mitmPool},
	}
	defer transport.CloseIdleConnections()
	client := &http.Client{Transport: transport, Timeout: 10 * time.Second}

	// 5. HTTPS MITM: request header injection -> upstream -> response JS rewrite!
	apiURL := fmt.Sprintf("https://secure.e2e.test:%d/api/data", httpsPort)
	resp, err := client.Get(apiURL)
	if err != nil {
		t.Fatalf("HTTPS GET %s through MITM proxy: %v", apiURL, err)
	}
	body, err := io.ReadAll(resp.Body)
	resp.Body.Close()
	if err != nil {
		t.Fatalf("read HTTPS response: %v", err)
	}
	if resp.StatusCode != http.StatusOK || resp.Header.Get("X-JS-Rewritten") != "yes" {
		t.Fatalf("unexpected HTTPS response status=%d headers=%v body=%s", resp.StatusCode, resp.Header, body)
	}
	if resp.TLS == nil || len(resp.TLS.PeerCertificates) == 0 || resp.TLS.PeerCertificates[0].Issuer.CommonName != "Mihomo Root CA" {
		t.Fatalf("expected TLS leaf signed by Mihomo Root CA, got TLS=%+v", resp.TLS)
	}
	var payload map[string]any
	if err := json.Unmarshal(body, &payload); err != nil {
		t.Fatalf("decode rewritten JSON %q: %v", body, err)
	}
	if payload["seenHeader"] != "proxycat-e2e" || payload["rewrittenBy"] != "module-js" || payload["ad"] != nil {
		t.Fatalf("MITM header + JS rewrite mismatch: %+v", payload)
	}
	hitsAfterAPI := httpsHits.Load()
	if hitsAfterAPI != 1 {
		t.Fatalf("expected 1 upstream HTTPS hit, got %d", hitsAfterAPI)
	}

	// 6. HTTPS MITM Map Local: served locally without dialing upstream!
	mockURL := fmt.Sprintf("https://secure.e2e.test:%d/mock", httpsPort)
	mockResp, err := client.Get(mockURL)
	if err != nil {
		t.Fatalf("HTTPS GET %s: %v", mockURL, err)
	}
	mockBody, _ := io.ReadAll(mockResp.Body)
	mockResp.Body.Close()
	if mockResp.StatusCode != http.StatusCreated || string(mockBody) != "mocked-offline" {
		t.Fatalf("local response mismatch: status=%d body=%q", mockResp.StatusCode, mockBody)
	}
	if httpsHits.Load() != hitsAfterAPI {
		t.Fatalf("Map Local unexpectedly dialed upstream: hits %d -> %d", hitsAfterAPI, httpsHits.Load())
	}

	// 7. Plain HTTP MITM: parameterized ProxyCat native module response-body rewrite!
	textURL := fmt.Sprintf("http://plain.e2e.test:%d/text", httpPort)
	httpResp, err := client.Get(textURL)
	if err != nil {
		t.Fatalf("HTTP GET %s through MITM proxy: %v", textURL, err)
	}
	httpBody, _ := io.ReadAll(httpResp.Body)
	httpResp.Body.Close()
	if httpResp.StatusCode != http.StatusOK || string(httpBody) != "hello e2e-v2" {
		t.Fatalf("plain HTTP MITM rewrite mismatch: status=%d body=%q", httpResp.StatusCode, httpBody)
	}

	// 8. Flush capture store + log file and inspect persisted capture records on disk.
	transport.CloseIdleConnections()
	StopLogFile()
	if got := CurrentLogFilePath(); got != "" {
		t.Fatalf("expected empty CurrentLogFilePath after StopLogFile, got %q", got)
	}
	logBytes, err := os.ReadFile(logPath)
	if err != nil || !strings.Contains(string(logBytes), "=== mihomo session started") || !strings.Contains(string(logBytes), "=== mihomo session ended") {
		t.Fatalf("unexpected log file contents (%v): %s", err, logBytes)
	}

	entries, err := os.ReadDir(captureDir)
	if err != nil {
		t.Fatalf("read capture dir: %v", err)
	}
	var events []rewrite.CaptureEvent
	for _, entry := range entries {
		if !strings.HasSuffix(entry.Name(), ".json") {
			continue
		}
		full := filepath.Join(captureDir, entry.Name())
		info, err := os.Stat(full)
		if err != nil || info.Mode().Perm() != 0o600 {
			t.Fatalf("capture file %s permissions = %v (err=%v), want 0600", entry.Name(), info.Mode().Perm(), err)
		}
		raw, err := os.ReadFile(full)
		if err != nil {
			t.Fatalf("read capture file %s: %v", entry.Name(), err)
		}
		var ev rewrite.CaptureEvent
		if err := json.Unmarshal(raw, &ev); err != nil {
			t.Fatalf("decode capture event %s: %v", entry.Name(), err)
		}
		events = append(events, ev)
	}
	if len(events) < 3 {
		t.Fatalf("expected at least 3 captured MITM events on disk, got %d: %+v", len(events), events)
	}
	var sawAPIReq, sawAPIResp, sawMock, sawHTTP bool
	for _, ev := range events {
		switch {
		case ev.URL == apiURL && ev.Phase == "request":
			sawAPIReq = true
		case ev.URL == apiURL && ev.Phase == "response" && strings.Contains(ev.After.Body, `"rewrittenBy":"module-js"`):
			sawAPIResp = true
		case ev.URL == mockURL && ev.Action == "local-response":
			sawMock = true
		case ev.URL == textURL && ev.After.Body == "hello e2e-v2":
			sawHTTP = true
		}
	}
	if !sawAPIReq || !sawAPIResp || !sawMock || !sawHTTP {
		t.Fatalf("missing expected capture records (apiReq=%t apiResp=%t mock=%t http=%t): %+v",
			sawAPIReq, sawAPIResp, sawMock, sawHTTP, events)
	}

	// 9. Clean shutdown closes the mixed-port listener and resets core state.
	Stop()
	if started.Load() {
		t.Fatal("started flag remained true after Stop")
	}
	if conn, err := net.DialTimeout("tcp", proxyAddr, 200*time.Millisecond); err == nil {
		_ = conn.Close()
		t.Fatalf("mixed-port listener %s still accepting connections after Stop", proxyAddr)
	}
}
