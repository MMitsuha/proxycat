package libmihomo

import (
	"encoding/json"
	"errors"
	"io"
	"net/netip"
	"os"
	"strconv"
	"strings"

	"github.com/metacubex/mihomo/common/structure"
	"go.yaml.in/yaml/v3"
)

var (
	errMultipleYAMLDocs = errors.New("expected a single YAML document")

	providerStructureDecoder = structure.NewDecoder(structure.Option{TagName: "provider", WeaklyTypedInput: true})
	groupStructureDecoder    = structure.NewDecoder(structure.Option{TagName: "group", WeaklyTypedInput: true})
)

func decodeSingleYAML(source string) (doc yaml.Node, extra *yaml.Node, err error) {
	reader := yaml.NewDecoder(strings.NewReader(source))
	if err = reader.Decode(&doc); err != nil {
		return doc, nil, err
	}
	var second yaml.Node
	if err = reader.Decode(&second); err == nil {
		return doc, &second, errMultipleYAMLDocs
	} else if !errors.Is(err, io.EOF) {
		return doc, nil, err
	}
	if doc.Kind == yaml.DocumentNode && len(doc.Content) != 1 {
		return doc, nil, errMultipleYAMLDocs
	}
	return doc, nil, nil
}

func isNullYAML(n *yaml.Node) bool {
	return n != nil && n.Kind == yaml.ScalarNode && n.ShortTag() == "!!null"
}

func encodeYAML2(v any) (string, error) {
	var out strings.Builder
	enc := yaml.NewEncoder(&out)
	enc.SetIndent(2)
	if err := enc.Encode(v); err != nil {
		_ = enc.Close()
		return "", err
	}
	return out.String(), enc.Close()
}

// DefaultRawConfig reads process-wide defaults which Validate can temporarily
// change. Release startMu immediately after decoding the snapshot.
func decodeProfileSnapshot(source string) (*mobileProfile, error) {
	startMu.Lock()
	defer startMu.Unlock()
	return decodeMobileProfile([]byte(source))
}

func parseNonZeroPort(s string) (uint16, bool) {
	p, err := strconv.ParseUint(s, 10, 16)
	return uint16(p), err == nil && p != 0
}

func parsePlainIP(s string) (netip.Addr, bool) {
	ip, err := netip.ParseAddr(s)
	return ip, err == nil && ip.Zone() == ""
}

func nonNilSlice[T any](s []T) []T {
	if s == nil {
		return []T{}
	}
	return s
}

func commitJSONFile(f *os.File, tempPath, finalPath string, value any) error {
	defer os.Remove(tempPath)
	err := json.NewEncoder(f).Encode(value)
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	return os.Rename(tempPath, finalPath)
}
