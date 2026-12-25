package libmihomo

import (
	"io"
	"io/fs"
	"net/netip"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/metacubex/mihomo/component/geodata"
	"github.com/metacubex/mihomo/component/geodata/router"
	"github.com/metacubex/mihomo/component/mmdb"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/rules/common"
	"github.com/oschwald/maxminddb-golang"
	"google.golang.org/protobuf/encoding/protowire"
	"google.golang.org/protobuf/proto"
)

// All readers and matchers belong to one batch. The core's Geo* constructors
// can change global state and initialize missing resources over the network.
type ruleTestData struct {
	raw       *config.RawConfig
	profileID string
	root      *os.Root
	files     map[string]string
	databases map[string]*maxminddb.Reader
	entries   map[string]map[string][]byte
	sites     map[string]router.DomainMatcher
	countries map[string]router.IPMatcher
	providers map[string]ruleTestCheck
}

func newRuleTestData(raw *config.RawConfig, profileID string) *ruleTestData {
	root, _ := os.OpenRoot(C.Path.HomeDir())
	d := &ruleTestData{
		raw: raw, profileID: profileID, root: root,
		files:     make(map[string]string),
		databases: make(map[string]*maxminddb.Reader),
		entries:   make(map[string]map[string][]byte),
		sites:     make(map[string]router.DomainMatcher),
		countries: make(map[string]router.IPMatcher),
		providers: make(map[string]ruleTestCheck),
	}
	// C.Path's case-insensitive Geo* lookups also rewrite global filenames.
	if root != nil {
		entries, _ := fs.ReadDir(root.FS(), ".")
		for _, entry := range entries {
			if entry.Type().IsRegular() {
				d.files[strings.ToLower(entry.Name())] = entry.Name()
			}
		}
	}
	return d
}

func (d *ruleTestData) close() {
	if d.root != nil {
		d.root.Close()
	}
	for _, db := range d.databases {
		if db != nil {
			db.Close()
		}
	}
}

func (d *ruleTestData) read(name string) []byte {
	if d.root == nil || !filepath.IsLocal(name) {
		return nil
	}
	// Reject aliases to a different profile's provider-cache directory.
	for parent := filepath.Dir(name); parent != "."; parent = filepath.Dir(parent) {
		info, err := d.root.Lstat(parent)
		if err != nil || !info.IsDir() {
			return nil
		}
	}
	info, err := d.root.Lstat(name)
	if err != nil || !info.Mode().IsRegular() || info.Size() <= 0 || info.Size() > 64<<20 {
		return nil
	}
	f, err := d.root.Open(name)
	if err != nil {
		return nil
	}
	defer f.Close()
	data := make([]byte, info.Size())
	if _, err = io.ReadFull(f, data); err != nil {
		return nil
	}
	return data
}

// Index wire slices once, decoding only the requested categories.
func (d *ruleTestData) entry(file, code string) []byte {
	index, ok := d.entries[file]
	if !ok {
		index = make(map[string][]byte)
		err := router.VisitGeoFields(d.read(d.files[file]), func(n protowire.Number, entry []byte) error {
			if n != 1 {
				return nil
			}
			key, err := router.GeoEntryCountry(entry)
			if err == nil {
				index[strings.ToLower(key)] = entry
			}
			return err
		})
		if err != nil {
			index = nil
		}
		d.entries[file] = index
	}
	return index[code]
}

func (d *ruleTestData) site(payload string) router.DomainMatcher {
	if m, ok := d.sites[payload]; ok {
		return m
	}
	d.sites[payload] = nil
	parts := strings.Split(payload, "@")
	entry := d.entry("geosite.dat", strings.TrimSpace(parts[0]))
	if entry == nil {
		return nil
	}
	var builder router.SuccinctMatcherBuilder
	err := router.VisitGeoFields(entry, func(n protowire.Number, b []byte) error {
		if n != 2 {
			return nil
		}
		var domain router.Domain
		if err := proto.Unmarshal(b, &domain); err != nil {
			return err
		}
		for _, attr := range parts[1:] {
			if attr := strings.TrimSpace(attr); attr != "" && !geodata.BooleanMatcher(attr).Match(&domain) {
				return nil
			}
		}
		return builder.Add(&domain)
	})
	if err != nil {
		return nil
	}
	d.sites[payload] = builder.Build()
	return d.sites[payload]
}

func (d *ruleTestData) database(file string) *maxminddb.Reader {
	if db, ok := d.databases[file]; ok {
		return db
	}
	data := d.read(d.files[file])
	db, _ := maxminddb.FromBytes(data)
	d.databases[file] = db
	return db
}

func (d *ruleTestData) geoIP(ip netip.Addr, code string) (bool, string) {
	if code == "lan" {
		rule, _ := common.NewGEOIP("lan", "", false, true)
		return rule.MatchIp(ip), ""
	}
	if d.raw.GeodataMode {
		key, negate := strings.CutPrefix(code, "!")
		matcher, ok := d.countries[key]
		if !ok {
			var group router.GeoIP
			if entry := d.entry("geoip.dat", key); entry != nil && proto.Unmarshal(entry, &group) == nil {
				matcher, _ = router.NewGeoIPMatcher(group.Cidr)
			}
			d.countries[key] = matcher
		}
		if matcher == nil {
			return false, "geo"
		}
		return matcher.Match(ip) != negate, ""
	}
	for _, name := range []string{"country.mmdb", "geoip.db", "geoip.metadb"} {
		if d.files[name] == "" {
			continue
		}
		db := d.database(name)
		if db == nil {
			return false, "geo"
		}
		switch db.Metadata.DatabaseType {
		case "sing-geoip", "Meta-geoip0":
			var value any
			if db.Lookup(ip.AsSlice(), &value) != nil {
				return false, "geo"
			}
			switch v := value.(type) {
			case string:
				return strings.EqualFold(v, code), ""
			case []any:
				for _, item := range v {
					if s, ok := item.(string); ok && strings.EqualFold(s, code) {
						return true, ""
					}
				}
			}
			return false, ""
		default:
			var record struct {
				Country struct {
					Code string `maxminddb:"iso_code"`
				} `maxminddb:"country"`
			}
			if db.Lookup(ip.AsSlice(), &record) != nil {
				return false, "geo"
			}
			return strings.EqualFold(record.Country.Code, code), ""
		}
	}
	return false, "geo"
}

func (d *ruleTestData) asn(ip netip.Addr, payload string) (bool, string) {
	db := d.database("asn.mmdb")
	if db == nil {
		return false, "geo"
	}
	switch db.Metadata.DatabaseType {
	case "GeoLite2-ASN", "DBIP-ASN-Lite (compat=GeoLite2-ASN)":
		var record mmdb.GeoLite2
		if db.Lookup(ip.AsSlice(), &record) != nil {
			return false, "geo"
		}
		return strconv.FormatUint(uint64(record.AutonomousSystemNumber), 10) == payload, ""
	case "ipinfo generic_asn_free.mmdb":
		var record mmdb.IPInfo
		if db.Lookup(ip.AsSlice(), &record) != nil {
			return false, "geo"
		}
		return strings.TrimPrefix(record.ASN, "AS") == payload, ""
	}
	return false, "geo"
}

func (d *ruleTestData) check(kind, payload string, params []string) ruleTestCheck {
	src, noResolve := common.ParseParams(params)
	switch kind {
	case "GEOSITE":
		key, negate := strings.CutPrefix(strings.ToLower(payload), "!")
		return func(m *C.Metadata) (bool, string) {
			host := m.RuleHost()
			if host == "" {
				return false, ""
			}
			matcher := d.site(key)
			if matcher == nil {
				return false, "geo"
			}
			return matcher.ApplyDomain(strings.ToLower(host)) != negate, ""
		}
	case "RULE-SET":
		return d.ruleSet(payload, src, noResolve)
	case "GEOIP", "SRC-GEOIP", "IP-ASN", "SRC-IP-ASN":
		src = src || strings.HasPrefix(kind, "SRC-")
		code := strings.ToLower(payload)
		return func(m *C.Metadata) (bool, string) {
			ip := m.DstIP
			if src {
				ip = m.SrcIP
				if !ip.IsValid() {
					return false, "context"
				}
			}
			if !ip.IsValid() {
				if noResolve {
					return false, "address"
				}
				return false, "dns"
			}
			if strings.HasSuffix(kind, "IP-ASN") {
				return d.asn(ip, payload)
			}
			return d.geoIP(ip, code)
		}
	}
	return unknownRuleTest("unsupported")
}
