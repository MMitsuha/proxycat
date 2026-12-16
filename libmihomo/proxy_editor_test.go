package libmihomo

import (
	"encoding/base64"
	"encoding/json"
	"strings"
	"testing"

	"go.yaml.in/yaml/v3"
)

const proxyEditorFixture = `# local settings
mode: rule
proxies:
  - name: Tokyo
    type: trojan
    server: old.example # primary endpoint
    port: 443
    password: "00123"
    ws-opts: {path: /custom}
proxy-groups:
  - name: Select
    type: select
    proxies: [Tokyo, DIRECT]
rules:
  - MATCH,Select
`

func TestProxyEditorUpdate(t *testing.T) {
	output, err := PatchProxyNode(proxyEditorFixture, "Tokyo", "", "", []byte(`{"server":"new.example","port":"8443"}`))
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"new.example", "# primary endpoint", "# local settings", "8443", `"00123"`, "/custom", "MATCH,Select", "[Tokyo, DIRECT]"} {
		if !strings.Contains(output, want) {
			t.Errorf("missing %q in %s", want, output)
		}
	}
	var preview struct {
		Nodes  []map[string]string
		Groups []string
	}
	data, err := ReadProxyNodes(output)
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(data, &preview); err != nil {
		t.Fatal(err)
	}
	if len(preview.Nodes) != 1 || preview.Nodes[0]["server"] != "new.example" || len(preview.Groups) != 1 || preview.Groups[0] != "Select" {
		t.Fatalf("unexpected preview: %#v", preview)
	}
}

func TestProxyEditorImportAndAddToGroup(t *testing.T) {
	data, err := ImportProxyLink("trojan://demo@edge.example:443?type=ws&path=%2Fedge#Node")
	if err != nil {
		t.Fatal(err)
	}
	var draft struct {
		Fields   map[string]string
		Template string
	}
	if err := json.Unmarshal(data, &draft); err != nil {
		t.Fatal(err)
	}
	if draft.Fields["password"] != "demo" || draft.Fields["name"] != "Node" {
		t.Fatalf("bad import: %#v", draft.Fields)
	}
	output, err := PatchProxyNode("proxy-groups: [{name: Select, type: select, proxies: [DIRECT]}]\nrules: [MATCH] # keep\n", "", draft.Template, "Select", []byte(`{"name":"Edited"}`))
	if err != nil {
		t.Fatal(err)
	}
	var profile struct {
		Nodes []struct {
			Name    string
			Options struct{ Path string } `yaml:"ws-opts"`
		} `yaml:"proxies"`
		Groups []struct{ Proxies []string } `yaml:"proxy-groups"`
	}
	if err := yaml.Unmarshal([]byte(output), &profile); err != nil {
		t.Fatal(err)
	}
	if len(profile.Nodes) != 1 || profile.Nodes[0].Name != "Edited" || profile.Nodes[0].Options.Path != "/edge" || strings.Join(profile.Groups[0].Proxies, ",") != "DIRECT,Edited" {
		t.Fatalf("unexpected profile: %s", output)
	}
}

func TestProxyEditorImportEncodedVLESS(t *testing.T) {
	const uuid = "17ca6a90-a74a-4c9b-b210-114056d92304"
	const publicKey = "ppQ9FwLrLIa0AOrp1WvcyiaQ37vg2WSy_CD4bIdiTUw"
	const query = "?remarks=HK-Reality+Example&tls=1&peer=front.example&udp=1&xtls=2&pbk=" + publicKey + "&sid=001122334455"
	for _, tc := range []struct {
		name, link, server string
	}{
		{"empty cipher and escaped scheme", `vless\://` + base64.RawStdEncoding.EncodeToString([]byte(":"+uuid+"@edge.example:443")) + query, "edge.example"},
		{"auto cipher and IPv6", "vless://" + base64.URLEncoding.EncodeToString([]byte("auto:"+uuid+"@[2001:db8::1]:443")) + query, "2001:db8::1"},
		{"none cipher", "vless://" + base64.RawStdEncoding.EncodeToString([]byte("none:"+uuid+"@edge.example:443")) + query, "edge.example"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			data, err := ImportProxyLink(" \n" + tc.link + "\n ")
			if err != nil {
				t.Fatal(err)
			}
			var draft struct {
				Fields   map[string]string
				Template string
			}
			if err := json.Unmarshal(data, &draft); err != nil {
				t.Fatal(err)
			}
			for key, want := range map[string]string{
				"name": "HK-Reality Example", "type": "vless", "uuid": uuid, "server": tc.server, "port": "443",
				"tls": "true", "servername": "front.example", "udp": "true", "flow": "xtls-rprx-vision",
				"reality-opts": `{"public-key":"` + publicKey + `","short-id":"001122334455"}`,
			} {
				if got := draft.Fields[key]; got != want {
					t.Errorf("%s = %q, want %q", key, got, want)
				}
			}
			profile, err := PatchProxyNode("mode: rule\n", "", draft.Template, "", []byte(`{}`))
			if err != nil {
				t.Fatal(err)
			}
			if err := Validate([]byte(profile)); err != nil {
				t.Fatal(err)
			}
		})
	}
}

func TestProxyEditorRejectsInvalidChanges(t *testing.T) {
	for _, fields := range []string{`{"name":"Tokyo","type":"http","server":"test.example","port":"80"}`, `{"name":"Select","type":"http","server":"test.example","port":"80"}`, `{"name":"A","type":"http","server":"test.example","port":"65536"}`} {
		if _, err := PatchProxyNode(proxyEditorFixture, "", "", "", []byte(fields)); err == nil {
			t.Errorf("accepted %s", fields)
		}
	}
	for _, link := range []string{
		"something invalid",
		"trojan://a@edge.example:443#A\ntrojan://b@edge.example:443#B",
		"vless://" + base64.RawStdEncoding.EncodeToString([]byte("edge.example:443")),
		"vless://" + base64.RawStdEncoding.EncodeToString([]byte("other:abc@edge.example:443")),
		"vless://" + base64.RawStdEncoding.EncodeToString([]byte("none::abc@edge.example:443")),
	} {
		if _, err := ImportProxyLink(link); err == nil {
			t.Fatal("accepted invalid or multiple links")
		}
	}
}

func TestProxyEditorHTTPSCredentials(t *testing.T) {
	data, err := ImportProxyLink("https://my%40user:p%3A%2Fword@edge.example:8443#Office")
	if err != nil {
		t.Fatal(err)
	}
	var draft struct {
		Fields   map[string]string
		Template string
	}
	if err := json.Unmarshal(data, &draft); err != nil {
		t.Fatal(err)
	}
	if draft.Fields["username"] != "my@user" || draft.Fields["password"] != "p:/word" {
		t.Fatal("URL credentials did not round-trip")
	}
	var node struct {
		SkipVerify bool `yaml:"skip-cert-verify"`
	}
	if err := yaml.Unmarshal([]byte(draft.Template), &node); err != nil {
		t.Fatal(err)
	}
	if node.SkipVerify {
		t.Fatal("an HTTPS link should verify the server certificate")
	}
}

func TestProxyEditorManualNode(t *testing.T) {
	const profile = "proxy-groups:\n  - {name: Select, type: select, proxies: [DIRECT]}\nrules: ['MATCH,Select']\n"
	got, err := PatchProxyNode(profile, "", "", "Select", []byte(`{"name":"Office","type":"http","server":"proxy.example","port":"8080","password":"0123"}`))
	if err != nil {
		t.Fatal(err)
	}
	if err := Validate([]byte(got)); err != nil {
		t.Fatal(err)
	}
	var parsed struct {
		Proxies []struct {
			Name, Password string
			Port           int
		}
	}
	if err := yaml.Unmarshal([]byte(got), &parsed); err != nil {
		t.Fatal(err)
	}
	if len(parsed.Proxies) != 1 || parsed.Proxies[0].Password != "0123" || parsed.Proxies[0].Port != 8080 {
		t.Fatal("manual fields did not round-trip")
	}
}

func TestProxyEditorTypedOptions(t *testing.T) {
	const source = `proxies:
  - name: Lab
    type: vless
    server: host.example
    port: 443
    udp: true
    ws-opts:
      headers:
        X-Test: "001" # keep nested comment
      path: /old
    future-option: "001"
    alpn: [h2]
`
	data, err := ReadProxyNodes(source)
	if err != nil {
		t.Fatal(err)
	}
	var catalog struct{ Nodes []map[string]string }
	if err := json.Unmarshal(data, &catalog); err != nil {
		t.Fatal(err)
	}
	fields := catalog.Nodes[0]
	if fields["future-option"] != "\"001\"" || fields["udp"] != "true" || fields["alpn"] != `["h2"]` || !strings.Contains(fields["ws-opts"], "\"X-Test\":\"001\"") {
		t.Fatalf("incomplete field projection: %#v", fields)
	}
	out, err := PatchProxyNode(source, "Lab", "", "", []byte(`{"udp":"false","ws-opts":"{\"path\":\"/new\",\"headers\":{\"X-Test\":\"001\"}}","future-option":"[1,\"02\",false]","alpn":null}`))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(out, "# keep nested comment") {
		t.Fatal("lost an untouched nested comment")
	}
	var parsed struct{ Proxies []map[string]any }
	if err := yaml.Unmarshal([]byte(out), &parsed); err != nil {
		t.Fatal(err)
	}
	row := parsed.Proxies[0]
	if _, ok := row["alpn"]; ok {
		t.Fatal("did not remove optional key")
	}
	if row["udp"] != false || row["ws-opts"].(map[string]any)["path"] != "/new" {
		t.Fatal("incorrect field values or types")
	}
	extra := row["future-option"].([]any)
	if extra[0] != 1 || extra[1] != "02" || extra[2] != false {
		t.Fatal("incorrect extension field types")
	}
}

func TestProxyEditorEndpointlessNode(t *testing.T) {
	got, err := PatchProxyNode("mode: rule\n", "", "", "", []byte(`{"name":"MyDirect","type":"direct","udp":"true","interface-name":"en0"}`))
	if err != nil {
		t.Fatal(err)
	}
	if err := Validate([]byte(got)); err != nil {
		t.Fatal(err)
	}
}

func TestProxyEditorRejectsWrongFieldShapes(t *testing.T) {
	for _, fields := range []string{`{"ws-opts":"[]"}`, `{"alpn":"{}"}`, `{"udp":"off"}`, `{"type":"http"}`} {
		if _, err := PatchProxyNode(proxyEditorFixture, "Tokyo", "", "", []byte(fields)); err == nil {
			t.Fatalf("accepted %s", fields)
		}
	}
}

func TestProxyEditorNestedOptionsWithSharedValues(t *testing.T) {
	source := "headers: &defaults {Host: host.example}\nproxies:\n  - {name: 123, type: vless, ws-opts: {headers: *defaults, path: /old}}\n"
	changes, err := json.Marshal(map[string]string{"ws-opts": `{"headers":{"Host":"host.example"},"path":"/new"}`})
	if err != nil {
		t.Fatal(err)
	}
	got, err := PatchProxyNode(source, "123", "", "", changes)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(got, "*defaults") || !strings.Contains(got, "/new") {
		t.Fatal("shared headers lost")
	}
	changes, _ = json.Marshal(map[string]string{"ws-opts": `{"headers":{"Host":"other.example"},"path":"/new"}`})
	if _, err := PatchProxyNode(source, "123", "", "", changes); err == nil {
		t.Fatal("changed shared headers")
	}
}

func TestProxyEditorMieruPortRange(t *testing.T) {
	got, err := PatchProxyNode("mode: rule\n", "", "", "", []byte(`{"name":"Range","type":"mieru","server":"host.example","port-range":"440-450","transport":"TCP","username":"user","password":"pass"}`))
	if err != nil {
		t.Fatal(err)
	}
	if err := Validate([]byte(got)); err != nil {
		t.Fatal(err)
	}
}

func TestProxyEditorWireGuardPeerList(t *testing.T) {
	changes, err := json.Marshal(map[string]string{
		"name": "WG", "type": "wireguard", "peers": `[{"public-key":"0001","port":51820,"allowed-ips":["0.0.0.0/0"],"reserved":[0,1,255]}]`,
		"future-option": `{"large":18446744073709551615}`,
	})
	if err != nil {
		t.Fatal(err)
	}
	got, err := PatchProxyNode("mode: rule\n", "", "", "", changes)
	if err != nil {
		t.Fatal(err)
	}
	data, err := ReadProxyNodes(got)
	if err != nil {
		t.Fatal(err)
	}
	var projected struct{ Nodes []map[string]string }
	if err := json.Unmarshal(data, &projected); err != nil {
		t.Fatal(err)
	}
	fields := projected.Nodes[0]
	if !strings.Contains(fields["peers"], `"public-key":"0001"`) || !strings.Contains(fields["peers"], `"reserved":[0,1,255]`) || fields["future-option"] != `{"large":18446744073709551615}` {
		t.Fatal("nested data lost types or precision")
	}
}
