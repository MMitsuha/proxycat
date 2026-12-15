package libmihomo

import (
	"encoding/json"
	"errors"
	"testing"

	"github.com/metacubex/mihomo/component/scriptjob"
	"github.com/metacubex/mihomo/rewrite"
)

type notificationSink struct{ notices []scriptNotice }

func (s *notificationSink) Post(payload string) bool {
	var notice scriptNotice
	if json.Unmarshal([]byte(payload), &notice) != nil {
		return false
	}
	s.notices = append(s.notices, notice)
	return true
}

func TestRichTapRoundTrip(t *testing.T) {
	sink := new(notificationSink)
	SetRichScriptNotifier(sink)
	defer SetRichScriptNotifier(nil)
	const owner = "267eff33-2d9d-4f15-97ad-9fc2c15fc107"
	source := rewrite.CompatScript(`$notification.post("Report","Today","Ready",{"url":"https://news.test/", "media-url":"https://image.test/a.png",sound:true,clipboard:"ok"}); $done("ok")`, "", "surge", true)
	job := rewrite.CompatScript(`$notification.post("tapped","",$event.notification.body);$done("")`, "", "surge", true)
	defs, err := scriptjob.Parse([]scriptjob.RawDefinition{
		{ModuleID: owner, Kind: "event", Event: "notification", Name: "owner", Script: job},
		{ModuleID: "other", Kind: "event", Event: "notification", Name: "other", Script: job},
	})
	if err != nil {
		t.Fatal(err)
	}
	scriptjob.Active.Replace(defs)
	defer scriptjob.Active.Replace(nil)
	if _, err := rewrite.RunModuleScriptTask(t.Context(), source, "manual", "", []string{"image.test"}, owner); err != nil {
		t.Fatal(err)
	}
	if len(sink.notices) != 1 {
		t.Fatalf("delivery %+v", sink.notices)
	}
	n := sink.notices[0]
	if n.Token == "" || n.Title != "Report" || n.Subtitle != "Today" || n.Body != "Ready" || !n.Sound || n.OpenURL != "https://news.test/" || n.MediaURL != "https://image.test/a.png" || n.Clipboard != "ok" {
		t.Fatalf("wrong payload: %+v", n)
	}
	if err := consumeNotificationTap(t.Context(), n.Token); err != nil {
		t.Fatal(err)
	}
	if len(sink.notices) != 2 || sink.notices[1].Body != "Ready" {
		t.Fatalf("wrong callback %+v", sink.notices)
	}
	if err := consumeNotificationTap(t.Context(), n.Token); !errors.Is(err, scriptjob.ErrUnavailable) {
		t.Fatal("replay accepted")
	}
	scriptjob.Active.Replace(nil)
	if err := consumeNotificationTap(t.Context(), sink.notices[1].Token); !errors.Is(err, scriptjob.ErrUnavailable) {
		t.Fatal("stale tap accepted")
	}
}

func TestNotificationURLsRespectGrants(t *testing.T) {
	sink := new(notificationSink)
	SetRichScriptNotifier(sink)
	defer SetRichScriptNotifier(nil)
	source := rewrite.CompatScript(`$notify("T","","B",{"open-url":"file:///tmp/test","media-url":"https://unknown.test/x"});$done("")`, "", "qx", true)
	if _, err := rewrite.RunModuleScriptTask(t.Context(), source, "manual", "", nil, "demo"); err != nil {
		t.Fatal(err)
	}
	if len(sink.notices) != 1 || sink.notices[0].MediaURL != "" || sink.notices[0].OpenURL != "" {
		t.Fatalf("unsafe metadata: %+v", sink.notices)
	}
}
