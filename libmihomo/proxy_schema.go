package libmihomo

import (
	"encoding"
	"encoding/json"
	"reflect"
	"slices"
	"strings"
	"sync"

	"github.com/metacubex/mihomo/adapter/outbound"
)

// The names and option structs are the ones dispatched by adapter.ParseProxy.
// Read the actual decoder tags so additions to these structs, including nested
// transport and TLS options, also reach the forms on both Apple platforms.
var proxyEditorOptions = sync.OnceValue(func() map[string][]proxyOptionDescriptor {
	types := map[string]any{
		"anytls": outbound.AnyTLSOption{}, "direct": outbound.DirectOption{},
		"dns": outbound.DnsOption{}, "easytier": outbound.EasyTierOption{},
		"gost-relay": outbound.GostRelayOption{}, "http": outbound.HttpOption{},
		"hysteria": outbound.HysteriaOption{}, "hysteria2": outbound.Hysteria2Option{},
		"masque": outbound.MasqueOption{}, "mieru": outbound.MieruOption{},
		"openvpn": outbound.OpenVPNOption{}, "reject": outbound.RejectOption{},
		"rematch": outbound.RematchOption{}, "shadowquic": outbound.ShadowQuicOption{},
		"snell": outbound.SnellOption{}, "socks5": outbound.Socks5Option{},
		"ss": outbound.ShadowSocksOption{}, "ssh": outbound.SshOption{},
		"ssr": outbound.ShadowSocksROption{}, "sudoku": outbound.SudokuOption{},
		"tailscale": outbound.TailscaleOption{}, "trojan": outbound.TrojanOption{},
		"trusttunnel": outbound.TrustTunnelOption{}, "tuic": outbound.TuicOption{},
		"vless": outbound.VlessOption{}, "vmess": outbound.VmessOption{},
		"wireguard": outbound.WireGuardOption{}, "zerotier": outbound.ZeroTierOption{},
	}
	mux := describeProxyOption("smux", reflect.TypeFor[outbound.SingMuxOption]())
	for i := range mux.Children {
		if mux.Children[i].Key == "protocol" {
			mux.Children[i].Choices = []string{"h2mux", "smux", "yamux"}
		}
	}
	networks := map[string][]string{
		"vmess":  {"tcp", "ws", "http", "h2", "grpc", "mkcp", "kcp", "mekya"},
		"vless":  {"tcp", "ws", "http", "h2", "grpc", "xhttp"},
		"trojan": {"tcp", "ws", "grpc"},
	}
	catalog := make(map[string][]proxyOptionDescriptor, len(types))
	for name, option := range types {
		fields := []proxyOptionDescriptor{{Key: "type", Kind: "string", Required: true}}
		fields = append(fields, proxyStructFields(reflect.TypeOf(option))...)
		for i := range fields {
			switch fields[i].Key {
			case "ip-version":
				fields[i].Choices = []string{"dual", "ipv4", "ipv6", "ipv4-prefer", "ipv6-prefer"}
			case "network":
				fields[i].Choices = networks[name]
			case "plugin-opts":
				fields[i].Children = proxyPluginFields(true)
			case "obfs-opts":
				fields[i].Children = proxyPluginFields(false)
			}
		}
		// These wiki fields are valid on disk. This core always enables UDP
		// for direct, and predates the Snell v6 per-user client ID.
		switch name {
		case "direct":
			fields = append(fields, proxyOptionDescriptor{Key: "udp", Kind: "bool"})
		case "snell":
			fields = append(fields, proxyOptionDescriptor{Key: "userkey", Kind: "string"})
		}
		catalog[name] = append(fields, mux)
	}
	return catalog
})

type proxyOptionDescriptor struct {
	Key      string                  `json:"key"`
	Kind     string                  `json:"kind"`
	ItemKind string                  `json:"itemKind,omitempty"`
	Children []proxyOptionDescriptor `json:"children,omitempty"`
	Choices  []string                `json:"choices,omitempty"`
	Required bool                    `json:"required,omitempty"`
}

func proxyStructFields(typ reflect.Type) []proxyOptionDescriptor {
	var fields, embedded []proxyOptionDescriptor
	for i := 0; i < typ.NumField(); i++ {
		field := typ.Field(i)
		if field.Anonymous && field.Type.Kind() == reflect.Struct {
			embedded = append(embedded, proxyStructFields(field.Type)...)
			continue
		}
		key, flags, _ := strings.Cut(field.Tag.Get("proxy"), ",")
		if !field.IsExported() || key == "" || key == "-" {
			continue
		}
		option := describeProxyOption(key, field.Type)
		option.Required = !slices.Contains(strings.Split(flags, ","), "omitempty")
		fields = append(fields, option)
	}
	return append(fields, embedded...)
}

func describeProxyOption(key string, typ reflect.Type) proxyOptionDescriptor {
	for typ.Kind() == reflect.Pointer {
		typ = typ.Elem()
	}
	field := proxyOptionDescriptor{Key: key}
	if reflect.PointerTo(typ).Implements(reflect.TypeFor[encoding.TextUnmarshaler]()) {
		field.Kind = "string"
		return field
	}
	switch typ.Kind() {
	case reflect.Bool:
		field.Kind = "bool"
	case reflect.String:
		field.Kind = "string"
	case reflect.Int, reflect.Int8, reflect.Int16, reflect.Int32, reflect.Int64,
		reflect.Uint, reflect.Uint8, reflect.Uint16, reflect.Uint32, reflect.Uint64:
		field.Kind = "integer"
	case reflect.Float32, reflect.Float64:
		field.Kind = "number"
	case reflect.Slice, reflect.Array:
		// mihomo accepts WireGuard reserved bytes as a list or base64 text.
		if typ.Elem().Kind() == reflect.Uint8 {
			field.Kind = "any"
			break
		}
		item := describeProxyOption("", typ.Elem())
		field.Kind, field.ItemKind, field.Children = "array", item.Kind, item.Children
	case reflect.Map:
		field.Kind, field.ItemKind = "object", describeProxyOption("", typ.Elem()).Kind
	case reflect.Struct:
		field.Kind, field.Children = "object", proxyStructFields(typ)
	default:
		field.Kind = "any"
	}
	return field
}

// Shadowsocks and Snell dispatch these free-form maps to unexported plugin
// structs with separate "obfs" tags. Include the union of their fields; the
// plugin selected by the user determines which values are meaningful.
func proxyPluginFields(shadowsocks bool) []proxyOptionDescriptor {
	var fields []proxyOptionDescriptor
	add := func(kind, keys string) {
		for _, key := range strings.Fields(keys) {
			fields = append(fields, proxyOptionDescriptor{Key: key, Kind: kind})
		}
	}
	add("string", "mode host username password fingerprint certificate private-key name-cert-verify version-hint restls-script")
	add("bool", "skip-cert-verify force-tls12")
	add("integer", "version")
	fields = append(fields, proxyOptionDescriptor{Key: "alpn", Kind: "array", ItemKind: "string"})
	if shadowsocks {
		add("string", "path key crypt")
		add("bool", "tls mux v2ray-http-upgrade v2ray-http-upgrade-fast-open nocomp acknodelay")
		add("integer", "conn autoexpire scavengettl mtu ratelimit sndwnd rcvwnd datashard parityshard dscp nodelay interval resend nc sockbuf smuxver smuxbuf framesize streambuf keepalive")
		fields = append(fields, describeProxyOption("ech-opts", reflect.TypeFor[outbound.ECHOptions]()),
			proxyOptionDescriptor{Key: "headers", Kind: "object", ItemKind: "string"})
	}
	return fields
}

func proxySchemaKind(protocol, key string) string {
	for _, option := range proxyEditorOptions()[protocol] {
		if option.Key == key {
			return option.Kind
		}
	}
	return ""
}

// ProxyEditorSchema returns the option catalog for the embedded core.
func ProxyEditorSchema() ([]byte, error) {
	return json.Marshal(proxyEditorOptions())
}
