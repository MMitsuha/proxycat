package libmihomo

import (
	"context"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/metacubex/mihomo/log"
	"google.golang.org/grpc"

	pb "github.com/proxycat/libmihomo/proto/command"
)

// Called with a running core whose pending profile exceeds the reload budget.
func checkCommandReloadMemoryRefusal(t *testing.T) {
	t.Helper()
	// Darwin's Unix socket path length limit is smaller than a typical t.TempDir path.
	dir, err := os.MkdirTemp("/tmp", "pcmd-reload-")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(dir)
	socket := filepath.Join(dir, "command.sock")
	if err := StartCommandServer(socket); err != nil {
		t.Fatal(err)
	}
	defer StopCommandServer()
	client := NewCommandClient(nil, nil)
	if err := client.Connect(socket); err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	if err := client.Reload(); !IsReloadMemoryError(err) {
		t.Fatalf("command reload returned %v, want memory refusal", err)
	}
}

type commandClientTestDelegate struct {
	connected    chan struct{}
	disconnected chan string
	status       chan *CommandStatus
}

func newCommandClientTestDelegate() *commandClientTestDelegate {
	return &commandClientTestDelegate{
		connected:    make(chan struct{}, 1),
		disconnected: make(chan string, 1),
		status:       make(chan *CommandStatus, 1),
	}
}

func (d *commandClientTestDelegate) OnConnected() {
	select {
	case d.connected <- struct{}{}:
	default:
	}
}

func (d *commandClientTestDelegate) OnDisconnected(message string) {
	select {
	case d.disconnected <- message:
	default:
	}
}

func (d *commandClientTestDelegate) OnStatus(status *CommandStatus) {
	select {
	case d.status <- status:
	default:
	}
}

func (d *commandClientTestDelegate) OnLog(int, string, int64) {}

func TestCommandClientStreamsStatusAndCloses(t *testing.T) {
	dir, err := os.MkdirTemp("/tmp", "pcmd-")
	if err != nil {
		t.Fatalf("create temp dir: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })

	socketPath := filepath.Join(dir, "command.sock")
	if err := StartCommandServer(socketPath); err != nil {
		t.Fatalf("start command server: %v", err)
	}
	t.Cleanup(StopCommandServer)

	delegate := newCommandClientTestDelegate()
	client := NewCommandClient(delegate, &CommandClientConfig{
		SubscribeStatus:  true,
		StatusIntervalMs: 10,
	})
	if err := client.Connect(socketPath); err != nil {
		t.Fatalf("connect command client: %v", err)
	}
	t.Cleanup(client.Close)

	select {
	case <-delegate.connected:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for connected callback")
	}

	select {
	case status := <-delegate.status:
		if status == nil {
			t.Fatal("status callback received nil status")
		}
		if status.CounterEpoch == "" {
			t.Fatal("status stream missing counter epoch")
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for status callback")
	}

	client.Close()
	select {
	case message := <-delegate.disconnected:
		if message != "" {
			t.Fatalf("disconnect message = %q, want empty", message)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for disconnected callback")
	}
}

func TestCommandClientRejectsEmptySocketPath(t *testing.T) {
	client := NewCommandClient(nil, nil)
	if err := client.Connect(""); err == nil {
		t.Fatal("Connect empty socket path succeeded")
	}
}

func TestCommandClientRefreshesLogLevelWithoutReloadingProfile(t *testing.T) {
	dir, err := os.MkdirTemp("/tmp", "pcmd-level-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	socket := filepath.Join(dir, "command.sock")
	if err := StartCommandServer(socket); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(StopCommandServer)
	client := NewCommandClient(nil, nil)
	if err := client.Connect(socket); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(client.Close)

	resetSettingsPath(t)
	path := filepath.Join(dir, "settings.json")
	SetRuntimeSettingsPath(path)
	SetLogFileDir(dir)
	t.Cleanup(func() {
		StopLogFile()
		SetLogFileDir("")
	})
	logPath, err := StartLogFile()
	if err != nil {
		t.Fatal(err)
	}
	events := make(chan stampedLogEvent, logStreamBuffer)
	sub := log.Subscribe()
	defer log.UnSubscribe(sub)
	go drainLogSubscription(context.Background(), sub, events)

	change := func(snapshot string, want log.LogLevel) {
		t.Helper()
		if err := os.WriteFile(path, []byte(snapshot), 0600); err != nil {
			t.Fatal(err)
		}
		if err := client.RefreshLogLevel(); err != nil {
			t.Fatal(err)
		}
		if got := log.Level(); got != want {
			t.Fatalf("core log level after RPC = %s, want %s", got, want)
		}
	}
	log.Infoln("threshold-test hidden info")
	log.Warnln("threshold-test visible warning")
	change(`{"logLevel":4}`, log.SILENT)
	log.Errorln("threshold-test hidden error")
	change(`{"logLevel":0}`, log.DEBUG)
	log.Debugln("threshold-test visible debug")

	var seen []string
	want := []string{"threshold-test visible warning", "threshold-test visible debug"}
	timeout := time.After(2 * time.Second)
	for !slices.Contains(seen, want[1]) {
		select {
		case event := <-events:
			if strings.HasPrefix(event.event.Payload, "threshold-test") {
				seen = append(seen, event.event.Payload)
			}
		case <-timeout:
			t.Fatalf("timed out reading log stream: %v", seen)
		}
	}
	if !slices.Equal(seen, want) {
		t.Errorf("stream messages = %v, want %v", seen, want)
	}

	deadline := time.Now().Add(2 * time.Second)
	for {
		data, err := os.ReadFile(logPath)
		if err != nil {
			t.Fatal(err)
		}
		contents := string(data)
		if strings.Contains(contents, want[1]) {
			if !strings.Contains(contents, want[0]) || strings.Contains(contents, "threshold-test hidden") {
				t.Errorf("unexpected recorded messages: %s", contents)
			}
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for session file: %s", contents)
		}
		time.Sleep(time.Millisecond)
	}
}

func TestCommandClientReportsMissingSocket(t *testing.T) {
	dir, err := os.MkdirTemp("/tmp", "pcmd-missing-")
	if err != nil {
		t.Fatalf("create temp dir: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })

	delegate := newCommandClientTestDelegate()
	client := NewCommandClient(delegate, &CommandClientConfig{
		SubscribeStatus:  true,
		StatusIntervalMs: 10,
	})
	if err := client.Connect(filepath.Join(dir, "missing.sock")); err != nil {
		t.Fatalf("connect missing socket: %v", err)
	}
	t.Cleanup(client.Close)

	select {
	case <-delegate.connected:
		t.Fatal("connected callback fired for missing socket")
	case message := <-delegate.disconnected:
		if message == "" {
			t.Fatal("missing socket disconnected with empty message")
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for missing-socket disconnect callback")
	}
}

type pausedSubscriptions struct {
	pb.CommandClient
	openLogs chan struct{}
}

func (p *pausedSubscriptions) SubscribeStatus(ctx context.Context, _ *pb.StatusRequest, _ ...grpc.CallOption) (pb.Command_SubscribeStatusClient, error) {
	return nil, context.Canceled
}

func (p *pausedSubscriptions) SubscribeLogs(ctx context.Context, _ *pb.LogRequest, _ ...grpc.CallOption) (pb.Command_SubscribeLogsClient, error) {
	<-p.openLogs
	return nil, context.Canceled
}

func TestCommandClientCloseDuringStreamStartup(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		delegate := newCommandClientTestDelegate()
		client := NewCommandClient(delegate, &CommandClientConfig{SubscribeStatus: true, SubscribeLogs: true})
		rpc := &pausedSubscriptions{openLogs: make(chan struct{})}
		session := newCommandClientSession(nil, rpc, delegate)
		client.session = session
		closed := make(chan struct{})
		go func() { client.Close(); close(closed) }()
		// Force Close into Wait before the first stream can start.
		synctest.Wait()
		select {
		case <-closed:
			t.Fatal("Close returned before startup")
		default:
		}
		go session.start(client.config)
		synctest.Wait()
		// Status has failed and drained, while logs are still opening.
		select {
		case <-delegate.disconnected:
		default:
			t.Error("first stream did not finish")
		}
		select {
		case <-closed:
			t.Error("Close returned while opening logs")
		default:
		}
		close(rpc.openLogs)
		<-closed
		select {
		case <-delegate.disconnected:
			t.Error("duplicate disconnect")
		default:
		}
	})
}
