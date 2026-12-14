package libmihomo

import (
	"strings"
	"testing"
)

func TestModuleCronSyntax(t *testing.T) {
	const path = "https://scripts.test/a.js"
	for _, tc := range []struct{ line, cron string }{
		{"[Script]\nDaily = type=cron, cronexp=0 6,18 * * *, timezone=Asia/Tokyo, script-path=" + path, "CRON_TZ=Asia/Tokyo 0 6,18 * * *"},
		{"[Script]\ncron 0 15 9 ? JAN MON#2 2030 script-path=" + path, "0 15 9 ? JAN MON#2 2030"},
		{"[Script]\ncron \"0 5 8 LW * ?\" script-path=" + path, "0 5 8 LW * ?"},
		{"[task_local]\n0 10 8 ? * 1-7 " + path + ", tag=Daily", "0 10 8 ? * 1-7"},
		{"0 10 8 ? * 1-7 2030 " + path + ", tag=Daily", "0 10 8 ? * 1-7 2030"},
		{"@monthly " + path, "@monthly"},
	} {
		out, block, _ := importedModuleForTest(t, moduleInput{ID: "module", Source: tc.line, Scripts: map[string]string{path: "$done({})"}})
		if len(block.Jobs) != 1 || block.Jobs[0].Cron != tc.cron || len(out.Warnings) != 0 {
			t.Errorf("%s: %+v / %+v", tc.line, block, out.Warnings)
		}
	}
}

func TestModuleScriptEvents(t *testing.T) {
	const path = "https://scripts.test/a.js"
	for _, tc := range []struct{ line, kind, event string }{
		{"[Script]\nTap = type=event,event-name=notification,script-path=" + path, "event", "notification"},
		{"[Script]\nevent notification script-path=" + path, "event", "notification"},
		{"event-notification " + path, "event", "notification"},
		{"event-network " + path, "network-changed", ""},
	} {
		_, scopes, err := compileModule(moduleInput{ID: "module", Source: tc.line, Scripts: map[string]string{path: "$done({})"}})
		if err != nil || len(scopes) != 1 || len(scopes[0].Jobs) != 1 || scopes[0].Jobs[0].Event != tc.event || scopes[0].Jobs[0].Kind != tc.kind {
			t.Errorf("%s: %+v / %v", tc.line, scopes, err)
		}
	}
	out, block, _ := importedModuleForTest(t, moduleInput{ID: "module", Source: "[Script]\nBad = type=cron,cronexp=\"* * * * * *\",script-path=" + path + "\nGood = type=generic,script-path=" + path, Scripts: map[string]string{path: "$done({})"}})
	if len(block.Jobs) != 1 || len(out.Warnings) != 1 || !strings.Contains(out.Warnings[0], "interval") {
		t.Fatalf("bad schedule not skipped: %+v", out)
	}
}
