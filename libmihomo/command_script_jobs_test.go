package libmihomo

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"

	"github.com/metacubex/mihomo/component/scriptjob"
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
	if err := json.Unmarshal(data, &jobs); err != nil || len(jobs) != 1 || jobs[0].Name != "输入" {
		t.Fatalf("list returned %s, err=%v", data, err)
	}
	reply, err := client.RunScriptJob("输入", "こんにちは")
	if err != nil || reply.Output != "manual こんにちは" {
		t.Fatalf("run returned %+v, err=%v", reply, err)
	}
	scriptjob.Active.Replace(nil)
	if _, err := client.RunScriptJob("输入", ""); err == nil {
		t.Fatal("removed job was still runnable")
	}
}
