package libmihomo

import (
	"context"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"path/filepath"
	"testing"

	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"

	pb "github.com/proxycat/libmihomo/proto/command"
)

func TestGroupMemberSourcesDisambiguateProviderNodes(t *testing.T) {
	path := tunnelTestSession(t)
	if path == "" {
		return
	}
	writeTunnelTestFile(t, path, `proxy-providers:
  first: {type: inline, payload: [{name: shared, type: direct}]}
  second: {type: inline, payload: [{name: shared, type: direct}, {name: other, type: direct}]}
proxy-groups:
  - {name: Pick, type: select, use: [second]}
  - {name: Both, type: select, use: [second, first]}
rules: ['MATCH,DIRECT']
`)
	if err := Start(); err != nil {
		t.Fatal(err)
	}
	defer Stop()
	resp, err := doControllerRequest(t.Context(), &pb.ControllerRequestRequest{
		Method: "POST", Path: "/proxycat/group-members", Body: []byte(`["shared"]`),
	})
	if err != nil {
		t.Fatal(err)
	}
	var groups map[string]map[string][]string
	if err := json.Unmarshal(resp.Body, &groups); err != nil {
		t.Fatal(err)
	}
	if got := groups["Pick"]["shared"]; len(got) != 1 || got[0] != "second" || len(groups["Pick"]) != 1 {
		t.Fatalf("Pick returned %v", groups["Pick"])
	}
	if got := groups["Both"]["shared"]; len(got) != 2 || got[0] != "second" || got[1] != "first" {
		t.Fatalf("Both returned %v", groups["Both"])
	}
}

func TestControllerRequestUsesUnixHTTPAndPreservesEscapedPath(t *testing.T) {
	oldPath := controllerSocketPath.Load()
	dir := testSocketDir(t)

	socketPath := filepath.Join(dir, "controller.sock")
	listener, err := net.Listen("unix", socketPath)
	if err != nil {
		t.Fatalf("listen unix: %v", err)
	}

	server := &http.Server{
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.Method != http.MethodPut {
				t.Errorf("method = %s, want PUT", r.Method)
			}
			if got := r.URL.EscapedPath(); got != "/proxies/JP%2FTokyo" {
				t.Errorf("escaped path = %q, want /proxies/JP%%2FTokyo", got)
			}
			if got := r.Header.Get("Content-Type"); got != "application/json" {
				t.Errorf("content-type = %q, want application/json", got)
			}
			body, err := io.ReadAll(r.Body)
			if err != nil {
				t.Errorf("read body: %v", err)
			}
			if string(body) != `{"name":"node"}` {
				t.Errorf("body = %q", body)
			}
			w.WriteHeader(http.StatusCreated)
			_, _ = w.Write([]byte(`{"ok":true}`))
		}),
	}
	go func() {
		_ = server.Serve(listener)
	}()
	t.Cleanup(func() {
		_ = server.Close()
		controllerSocketPath.Store(oldPath)
	})

	controllerSocketPath.Store(socketPath)
	resp, err := doControllerRequest(context.Background(), &pb.ControllerRequestRequest{
		Method:      "put",
		Path:        "/proxies/JP%2FTokyo",
		ContentType: "application/json",
		Body:        []byte(`{"name":"node"}`),
	})
	if err != nil {
		t.Fatalf("controller request: %v", err)
	}
	if resp.GetStatus() != http.StatusCreated {
		t.Fatalf("status = %d, want 201", resp.GetStatus())
	}
	if string(resp.GetBody()) != `{"ok":true}` {
		t.Fatalf("body = %q, want {\"ok\":true}", resp.GetBody())
	}
}

func TestControllerRequestRejectsRelativePath(t *testing.T) {
	_, err := doControllerRequest(context.Background(), &pb.ControllerRequestRequest{
		Method: "GET",
		Path:   "proxies",
	})
	if status.Code(err) != codes.InvalidArgument {
		t.Fatalf("status.Code(err) = %s, want InvalidArgument; err=%v", status.Code(err), err)
	}
}

func TestNativeDiagnosticsDoNotUseHTTPOrResolveUnknownIPs(t *testing.T) {
	old := trafficProfileID.Load()
	t.Cleanup(func() { trafficProfileID.Store(old) })
	trafficProfileID.Store("applied")
	got, err := doControllerRequest(t.Context(), &pb.ControllerRequestRequest{
		Method: "GET", Path: "/proxycat/applied-profile",
	})
	if err != nil || got.Status != http.StatusOK || string(got.Body) != "applied" {
		t.Fatalf("profile = %v, err = %v", got, err)
	}
	for address, status := range map[string]int32{
		"192.0.2.1": 200, "2001:db8::1": 200, "unknown.test": 400, "fe80::1%en0": 400, "": 400,
	} {
		result, err := doControllerRequest(t.Context(), &pb.ControllerRequestRequest{
			Method: "POST", Path: "/proxycat/dns-mapping", Body: []byte(address),
		})
		if err != nil || result.Status != status {
			t.Fatalf("lookup %q: %v %v", address, result, err)
		}
		if status == http.StatusOK {
			var mapping map[string]any
			if json.Unmarshal(result.Body, &mapping) != nil || mapping["host"] != "" || mapping["fake"] != false {
				t.Fatalf("unexpected mapping: %s", result.Body)
			}
		}
	}
}
