package libmihomo

import (
	"context"
	"encoding/json"

	"github.com/metacubex/mihomo/component/scriptjob"
)

// NotifyModuleEvent delivers lifecycle events only to the active generation.
func NotifyModuleEvent(event string) {
	if started.Load() {
		scriptjob.Active.Dispatch(event)
	}
}

// listScriptJobs returns the running core's manually invocable jobs in profile order.
func listScriptJobs() string {
	// Info contains only strings.
	b, _ := json.Marshal(scriptjob.Active.List())
	return string(b)
}

// runScriptJob runs a configured job in the tunnel process and returns its text result.
func runScriptJob(ctx context.Context, name, id, input string) (string, error) {
	return scriptjob.Active.Run(ctx, name, id, input)
}
