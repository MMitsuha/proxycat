package libmihomo

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"

	"github.com/metacubex/mihomo/component/scriptjob"
	pb "github.com/proxycat/libmihomo/proto/command"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

func TestManualJobOverCommandSocket(t *testing.T) {
	// A short path fits Darwin's Unix domain socket limit.
	dir, err := os.MkdirTemp("/tmp", "pc-job-")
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

	defs, err := scriptjob.Parse([]scriptjob.RawDefinition{{
		Name: "输入", Script: "function run(event) { return event.trigger + ' ' + event.input }",
	}})
	if err != nil {
		t.Fatal(err)
	}
	scriptjob.Active.Replace(defs)
	t.Cleanup(func() { scriptjob.Active.Replace(nil) })

	data, err := client.ListScriptJobs()
	if err != nil {
		t.Fatal(err)
	}
	var jobs []scriptjob.Info
	if err := json.Unmarshal(data, &jobs); err != nil || len(jobs) != 1 || jobs[0].Name != "输入" || jobs[0].ID == "" {
		t.Fatalf("list returned %s, err=%v", data, err)
	}
	previous := jobs[0]
	reply, err := client.RunScriptJob(previous.Name, previous.ID, "こんにちは")
	if err != nil || reply.Output != "manual こんにちは" {
		t.Fatalf("run returned %+v, err=%v", reply, err)
	}

	defs, err = scriptjob.Parse([]scriptjob.RawDefinition{{
		Name: previous.Name, Script: "function run(event) { return 'replacement' }",
	}})
	if err != nil {
		t.Fatal(err)
	}
	scriptjob.Active.Replace(defs)
	if reply, err := client.RunScriptJob(previous.Name, previous.ID, ""); err != nil || !reply.Unavailable {
		t.Fatalf("old details run returned %+v, err=%v", reply, err)
	}
	if _, err := client.grpcClient().RunScriptJob(context.Background(), &pb.RunScriptJobRequest{Name: previous.Name}); status.Code(err) != codes.FailedPrecondition {
		t.Fatalf("unversioned run returned %v", err)
	}
	current := scriptjob.Active.List()[0]
	if current.ID == previous.ID {
		t.Fatal("replacement reused the old job's identity")
	}
	reply, err = client.RunScriptJob(current.Name, current.ID, "")
	if err != nil || reply.Output != "replacement" {
		t.Fatalf("replacement run returned %+v, err=%v", reply, err)
	}

	scriptjob.Active.Replace(nil)
	if reply, err := client.RunScriptJob(current.Name, current.ID, ""); err != nil || !reply.Unavailable {
		t.Fatalf("removed job run returned %+v, err=%v", reply, err)
	}
}
