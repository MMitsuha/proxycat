package libmihomo

import (
	"encoding/json"
	"os"
	"slices"
	"strings"
	"testing"

	C "github.com/metacubex/mihomo/constant"
)

func TestMitmExamplesCanBeEdited(t *testing.T) {
	paths := []string{
		"../docs/examples/youtube-response.yaml",
		"../docs/examples/zhihu-response.yaml",
		"../youtube-ads-qx.yaml",
		"../youtube-ads-direct.yaml",
		// ddgksf2013 Quantumult X config ports (see docs/ddgksf2013-portability.md)
		"../docs/examples/ddgksf2013/bilibili-cc.yaml",
		"../docs/examples/ddgksf2013/bilibili-upos.yaml",
		"../docs/examples/ddgksf2013/bing-simplify.yaml",
		"../docs/examples/ddgksf2013/caiyun.yaml",
		"../docs/examples/ddgksf2013/cainiao.yaml",
		"../docs/examples/ddgksf2013/china-unicom.yaml",
		"../docs/examples/ddgksf2013/didi.yaml",
		"../docs/examples/ddgksf2013/endless-google.yaml",
		"../docs/examples/ddgksf2013/goofish.yaml",
		"../docs/examples/ddgksf2013/keep.yaml",
		"../docs/examples/ddgksf2013/moji-weather.yaml",
		"../docs/examples/ddgksf2013/netease-mail.yaml",
		"../docs/examples/ddgksf2013/pipixia.yaml",
		"../docs/examples/ddgksf2013/qidian.yaml",
		"../docs/examples/ddgksf2013/qishui-music.yaml",
		"../docs/examples/ddgksf2013/q-search.yaml",
		"../docs/examples/ddgksf2013/smzdm.yaml",
		"../docs/examples/ddgksf2013/taopiaopiao.yaml",
		"../docs/examples/ddgksf2013/vvebo.yaml",
		"../docs/examples/ddgksf2013/weread.yaml",
		"../docs/examples/ddgksf2013/wechat-applet.yaml",
		"../docs/examples/ddgksf2013/xiaoyuzhou.yaml",
		"../docs/examples/ddgksf2013/ximalaya.yaml",
		"../docs/examples/ddgksf2013/youtube-cc.yaml",
	}
	for _, path := range paths {
		t.Run(path, func(t *testing.T) {
			data, err := os.ReadFile(path)
			if err != nil {
				t.Fatal(err)
			}
			source := string(data)
			projection, err := ReadMitmEditorConfig(source)
			if err != nil {
				t.Fatal(err)
			}
			var cfg editorConfig
			if err := json.Unmarshal(projection, &cfg); err != nil {
				t.Fatal(err)
			}
			if cfg.RulesReadOnlyReason != "" || cfg.UnrepresentedRules != 0 {
				t.Errorf("rules unavailable in the native editor: %s (%d hidden)", cfg.RulesReadOnlyReason, cfg.UnrepresentedRules)
			}
			switch path {
			case "../docs/examples/youtube-response.yaml":
				if !slices.Equal(cfg.Domain, []string{"youtubei.googleapis.com"}) || !slices.Equal(cfg.Ports, []uint16{443}) ||
					len(cfg.Rules) != 1 || cfg.Rules[0].Action != "response-js-binary" {
					t.Error("downloaded snippet must contain only the YouTube HTTPS binary response rule")
				}
			case "../docs/examples/zhihu-response.yaml":
				hosts := []string{"api.zhihu.com", "page-info.zhihu.com", "www.zhihu.com", "appcloud2.zhihu.com", "m-cloud.zhihu.com"}
				if !slices.Equal(cfg.Domain, hosts) || !slices.Equal(cfg.Ports, []uint16{443}) || len(cfg.Rules) != 11 {
					t.Error("Zhihu example must include its eleven HTTPS response rules and their five hosts")
				}
				for _, rule := range cfg.Rules {
					if rule.Action != "response-js" || !strings.Contains(rule.URL, `\.zhihu\.com/`) || rule.Description == "" {
						t.Errorf("unexpected Zhihu rule %q", rule.URL)
					}
				}
			}
			disabled := false
			for i := range cfg.Rules {
				cfg.Rules[i].Enabled = &disabled
			}
			patch, err := json.Marshal(map[string]any{"rules": cfg.Rules})
			if err != nil {
				t.Fatal(err)
			}
			if _, err := PatchMitmEditorConfig(source, source, patch); err != nil {
				t.Errorf("cannot save rule edits: %v", err)
			}
		})
	}
}

func TestYouTubeProfileSkipsRedirectors(t *testing.T) {
	data, err := os.ReadFile("../youtube-ads-qx.yaml")
	if err != nil {
		t.Fatal(err)
	}
	cfg, err := prepareConfig(data, RuntimeSettings{})
	if err != nil {
		t.Fatal(err)
	}
	// RULE-SET matchers resolve their provider through the tunnel at runtime.
	// Evaluate the inline provider here without changing the running tunnel.
	for _, tc := range []struct {
		host string
		want bool
	}{
		{"redirector.googlevideo.com", false},
		{"redirector1.googlevideo.com", false},
		{"rr1---sn-example.googlevideo.com", true},
		{"youtubei.googleapis.com", true},
	} {
		matches := false
		for _, matcher := range cfg.Mitm.DomainMatchers {
			if provider, ok := matcher.(interface{ ProviderNames() []string }); ok {
				for _, name := range provider.ProviderNames() {
					matches = matches || cfg.RuleProviders[name].Match(&C.Metadata{Host: tc.host}, C.RuleMatchHelper{})
				}
			} else {
				matches = matches || matcher.MatchDomain(tc.host)
			}
		}
		if matches != tc.want {
			t.Errorf("MITM %s = %t, want %t", tc.host, matches, tc.want)
		}
	}
}
