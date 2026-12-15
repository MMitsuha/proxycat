package libmihomo

import (
	"encoding/hex"
	"encoding/json"
	"os"
	"slices"
	"strings"
	"testing"

	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/rewrite"
)

const (
	youtubeResponseExample = "../docs/examples/youtube-response.yaml"
	zhihuResponseExample   = "../docs/examples/zhihu-response.yaml"
	youtubeQXExample       = "../docs/examples/youtube-ads-qx.yaml"
	youtubeDirectExample   = "../docs/examples/youtube-ads-direct.yaml"
)

func TestMitmExamplesCanBeEdited(t *testing.T) {
	for _, path := range []string{youtubeResponseExample, zhihuResponseExample, youtubeQXExample, youtubeDirectExample} {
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
			case youtubeResponseExample:
				if !slices.Equal(cfg.Domain, []string{"youtubei.googleapis.com"}) || !slices.Equal(cfg.Ports, []uint16{443}) ||
					len(cfg.Rules) != 1 || cfg.Rules[0].Action != "response-js-binary" {
					t.Error("downloaded snippet must contain only the YouTube HTTPS binary response rule")
				}
			case zhihuResponseExample:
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
	data, err := os.ReadFile(youtubeQXExample)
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

func TestYouTubeDirectProfileRoutesByDomainBeforeMatch(t *testing.T) {
	data, err := os.ReadFile(youtubeDirectExample)
	if err != nil {
		t.Fatal(err)
	}
	const group = "YouTube"
	data = append(data, []byte(`
proxy-groups:
  - name: YouTube
    type: select
    proxies: [DIRECT]
`)...)
	profile, err := decodeMobileProfile(data)
	if err != nil {
		t.Fatal(err)
	}
	// Apply the example's instructions to the YouTube domain rules.
	for i, rule := range profile.Rule {
		if strings.HasPrefix(rule, "DOMAIN") && rule != "DOMAIN-SUFFIX,local,DIRECT" {
			profile.Rule[i] = strings.TrimSuffix(rule, ",DIRECT") + "," + group
		}
	}
	cfg, err := prepareProfileConfig(profile, len(data), RuntimeSettings{})
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct{ host, want string }{
		{"rr1---sn-example.googlevideo.com", group}, {"www.youtube.com", group},
		{"youtu.be", group}, {"youtubei.googleapis.com", group}, {"example.net", "DIRECT"},
	} {
		var outbound string
		for _, rule := range cfg.Rules {
			if matched, target := rule.Match(&C.Metadata{Host: tc.host, NetWork: C.TCP, DstPort: 443}, C.RuleMatchHelper{}); matched {
				outbound = target
				break
			}
		}
		if outbound != tc.want {
			t.Errorf("outbound for %s = %q, want %q", tc.host, outbound, tc.want)
		}
	}
}

func runExampleResponse(t *testing.T, path, url, body, bodyBytes string) string {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	projection, err := ReadMitmEditorConfig(string(data))
	if err != nil {
		t.Fatal(err)
	}
	var cfg editorConfig
	if err := json.Unmarshal(projection, &cfg); err != nil {
		t.Fatal(err)
	}
	input, err := json.Marshal(map[string]string{"url": url, "body": body, "bodyBytes": bodyBytes})
	if err != nil {
		t.Fatal(err)
	}
	for _, rule := range cfg.Rules {
		if rule.Action != "response-js" && rule.Action != "response-js-binary" {
			continue
		}
		pattern, err := rewrite.CompileRulePattern(rule.URL)
		if err != nil {
			t.Fatal(err)
		}
		matched, err := pattern.MatchString(url)
		if err != nil {
			t.Fatal(err)
		}
		if !matched {
			continue
		}
		// Exercise the example's rewrite entry point in the same JS runtime,
		// with in-memory storage and a synthetic response.
		source := `function run(event) {
  const storage = {getItem: () => null, setItem: () => {}};
` + rule.Script + `
  const {url, body, bodyBytes} = JSON.parse(event.input);
  const bytes = Uint8Array.from(bodyBytes.match(/../g) || [], pair => parseInt(pair, 16));
  const response = rewrite({url, status: 200, body, bodyBytes: bytes, request: {url, headers: {}}});
  return bodyBytes ? Array.from(response.bodyBytes, byte => byte.toString(16).padStart(2, "0")).join("") : response.body;
}`
		result, err := rewrite.RunScriptTask(t.Context(), source, "manual", string(input), nil)
		if err != nil {
			t.Fatal(err)
		}
		return result
	}
	t.Fatalf("no response script matches %s", url)
	return ""
}

func TestYouTubeExamplesRewritePlayerWithOptionalStatus(t *testing.T) {
	const base = "https://youtubei.googleapis.com/youtubei/v1/"
	for _, path := range []string{youtubeResponseExample, youtubeQXExample, youtubeDirectExample} {
		t.Run(path, func(t *testing.T) {
			// The input has empty adPlacements (field 7) and an unrelated
			// varint (field 1). The second case also supplies playabilityStatus.
			for _, tc := range []struct {
				name, input, want string
			}{
				{"missing status", "3a000801", "0801"},
				{"present status", "120208013a000801", "1219aa010af2d6b8c20404080140015a08f2f4d2f60102080108010801"},
			} {
				t.Run(tc.name, func(t *testing.T) {
					if got := runExampleResponse(t, path, base+"player", "", tc.input); got != tc.want {
						t.Errorf("player response = %s, want %s", got, tc.want)
					}
					// get_watch uses a field-1 content message with a field-2 player.
					wrap := func(player string) string {
						size := byte(len(player) / 2)
						return hex.EncodeToString([]byte{0x0a, size + 2, 0x12, size}) + player
					}
					if got, want := runExampleResponse(t, path, base+"get_watch", "", wrap(tc.input)), wrap(tc.want); got != want {
						t.Errorf("nested player response = %s, want %s", got, want)
					}
				})
			}
		})
	}
}

func TestZhihuExampleDispatchesByPath(t *testing.T) {
	for _, tc := range []struct {
		url, input, want string
	}{
		{"api.zhihu.com/topstory/recommend?referer=/moments_v3",
			`{"data":[{"type":"feed_advert"},{"type":"answer","offset":8}]}`, `{"data":[{"type":"answer","offset":1}]}`},
		{"api.zhihu.com/topstory/hot-lists/total?referer=/moments_v3",
			`{"data":[{"ad":true},{"id":2}]}`, `{"data":[{"id":2}]}`},
		{"api.zhihu.com/next-data?referer=/next-bff",
			`{"data":{"data":[{"type":"ad"},{"type":"answer"}]}}`, `{"data":{"data":[{"type":"answer"}]}}`},
		{"api.zhihu.com/next-render/v2?referer=/next-data",
			`{"data":[{"adjson":true},{"id":2}]}`, `{"data":[{"id":2}]}`},
		{"www.zhihu.com/api/v4/articles/42/recommendations?referer=/api/v4/answers",
			`{"data":[1],"ad_info":{},"paging":{},"recommend_info":{}}`, `{"data":[1]}`},
	} {
		t.Run(tc.url, func(t *testing.T) {
			if got := runExampleResponse(t, zhihuResponseExample, "https://"+tc.url, tc.input, ""); got != tc.want {
				t.Errorf("response = %s, want %s", got, tc.want)
			}
		})
	}
}
