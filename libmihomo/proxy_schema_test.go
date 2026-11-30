package libmihomo

import (
	"encoding/json"
	"strings"
	"testing"
)

// Exercise the JSON boundary used by Swift, including fields which aren't
// ordinary top-level scalars on an outbound's Go struct.
func TestProxyEditorSchema(t *testing.T) {
	data, err := ProxyEditorSchema()
	if err != nil {
		t.Fatal(err)
	}
	var schema map[string][]proxyOptionDescriptor
	if err = json.Unmarshal(data, &schema); err != nil {
		t.Fatal(err)
	}
	for _, proto := range strings.Fields("direct dns reject rematch ss ssr http socks5 snell vmess vless trojan anytls mieru sudoku hysteria hysteria2 tuic shadowquic wireguard easytier tailscale ssh masque trusttunnel zerotier openvpn gost-relay") {
		if protoFields := schema[proto]; len(protoFields) < 2 {
			t.Errorf("missing %s", proto)
		}
	}
	for _, tc := range []struct{ proto, path, kind, item string }{
		{"direct", "udp", "bool", ""}, {"snell", "userkey", "string", ""}, {"direct", "port", "", ""}, {"direct", "ip-version", "string", ""},
		{"http", "smux.brutal-opts.enabled", "bool", ""}, {"wireguard", "peers", "array", "object"},
		{"wireguard", "peers.allowed-ips", "array", "string"}, {"wireguard", "peers.reserved", "any", ""},
		{"ss", "plugin-opts.smuxver", "integer", ""}, {"ss", "plugin-opts.ech-opts.enable", "bool", ""},
		{"snell", "obfs-opts.restls-script", "string", ""}, {"vless", "xhttp-opts.download-settings.reality-opts.short-id", "string", ""},
		{"vmess", "tlsmirror-opts.embedded-traffic-generator.steps.next-step.goto-location", "integer", ""},
		{"http", "headers", "object", "string"}, {"vmess", "http-opts.headers", "object", "array"},
		{"http", "ProviderName", "", ""}, {"http", "-", "", ""}, {"rematch", "target-sub-rule", "string", ""},
	} {
		fields := schema[tc.proto]
		var found proxyOptionDescriptor
		for _, key := range strings.Split(tc.path, ".") {
			found = proxyOptionDescriptor{}
			for _, field := range fields {
				if field.Key == key {
					found = field
					break
				}
			}
			fields = found.Children
		}
		if found.Kind != tc.kind || found.ItemKind != tc.item {
			t.Errorf("%s.%s: got %s/%s, want %s/%s", tc.proto, tc.path, found.Kind, found.ItemKind, tc.kind, tc.item)
		}
	}
}

func TestProxyEditorChoices(t *testing.T) {
	data, err := ProxyEditorSchema()
	if err != nil {
		t.Fatal(err)
	}
	var schema map[string][]struct {
		Key      string
		Choices  []string
		Children []struct {
			Key     string
			Choices []string
		}
	}
	if err := json.Unmarshal(data, &schema); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct{ proto, key, want string }{
		{"http", "ip-version", "dual ipv4 ipv6 ipv4-prefer ipv6-prefer"},
		{"http", "smux.protocol", "h2mux smux yamux"},
		{"vmess", "network", "tcp ws http h2 grpc mkcp kcp mekya"},
		{"vless", "network", "tcp ws http h2 grpc xhttp"},
		{"trojan", "network", "tcp ws grpc"},
	} {
		got := ""
		for _, f := range schema[tc.proto] {
			if f.Key == tc.key {
				got = strings.Join(f.Choices, " ")
			}
			for _, c := range f.Children {
				if f.Key+"."+c.Key == tc.key {
					got = strings.Join(c.Choices, " ")
				}
			}
		}
		if got != tc.want {
			t.Errorf("%s.%s: got %q, want %q", tc.proto, tc.key, got, tc.want)
		}
	}
}
