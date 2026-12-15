package libmihomo

import (
	"bytes"
	"encoding/base64"
	"slices"
	"strings"
	"testing"

	"go.yaml.in/yaml/v3"
)

func TestImportLocalFiles(t *testing.T) {
	const asset = "https://cdn.test/a.png"
	in := moduleInput{Source: `[MITM]
hostname = example.test
[Map Local]
^https://example.test/picture data-type=file, data=/a.png, header="Cache-Control: no-cache|X-K: V", status-code=202
[Body Rewrite]
http-response-jq ^https://example.test/items jq-path=https://cdn.test/remove.jq
`, URL: "https://cdn.test/modules/demo.sgmodule"}
	preview, tls, _ := importedModuleForTest(t, in)
	if !slices.Equal(preview.FileURLs, []string{asset, "https://cdn.test/remove.jq"}) || len(tls.Rules) != 0 {
		t.Fatalf("preview: %+v", preview)
	}
	file := []byte{137, 80, 78, 71, 0, 0, 255}
	in.Files = map[string][]byte{asset: file, "https://cdn.test/remove.jq": []byte("del(.ads)")}
	out, tls, _ := importedModuleForTest(t, in)
	if len(tls.Rules) != 2 || tls.Rules[0].Status != 202 || tls.Rules[0].Headers["X-K"] != "V" || tls.Rules[0].Headers["Content-Type"] != "image/png" || tls.Rules[1].New != "del(.ads)" {
		t.Fatalf("%+v", out)
	}
	assertLocalBody(t, out, file)
}

func assertLocalBody(t *testing.T, out moduleOutput, want []byte) {
	t.Helper()
	var body struct {
		Mitm struct {
			Rules []struct {
				Base64 string `yaml:"body-base64"`
			}
		}
	}
	if err := yaml.Unmarshal([]byte(out.YAML), &body); err != nil {
		t.Fatal(err)
	}
	if len(body.Mitm.Rules) == 0 {
		t.Fatal("missing body")
	}
	got, err := base64.StdEncoding.DecodeString(body.Mitm.Rules[0].Base64)
	if err != nil || !bytes.Equal(got, want) {
		t.Fatalf("body %x %v", got, err)
	}
}

func TestImportLocalBinaryFormats(t *testing.T) {
	want := []byte{1, 0, 128, 255}
	encoded := base64.StdEncoding.EncodeToString(want)
	raw := base64.StdEncoding.EncodeToString(append([]byte("HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\n\r\n"), want...))
	for _, source := range []string{
		"[MITM]\nhostname=example.test\n[Map Local]\n^https://example.test/p data-type=base64, data=" + encoded,
		"hostname=example.test\n^https://example.test/p url simple-response " + raw,
		"hostname=example.test\n^https://example.test/p url echo-response application/octet-stream\\r\\nX-Cached: yes echo-response https://cdn.test/icon",
		"[MITM]\nhostname=example.test\n[Rewrite]\n^https://example.test/p mock-response-body data-type=file,data-path=https://cdn.test/icon",
		"http:\n  mitm: [example.test]\n  mock:\n    - match: ^https://example.test/p\n      base64: " + encoded,
	} {
		out, _, _ := importedModuleForTest(t, moduleInput{Source: source, Files: map[string][]byte{"https://cdn.test/icon": want}})
		if len(out.Warnings) > 0 {
			t.Fatal(out.Warnings)
		}
		assertLocalBody(t, out, want)
	}
}

func TestImportLocalLimitsAndHostScope(t *testing.T) {
	const line = "^https://demo.test/f data-type=file, data="
	const scoped = "[MITM]\nhostname=demo.test\n[Map Local]\n"
	const asset = "https://cdn.test/f"
	for _, in := range []moduleInput{
		{Source: scoped + line + "http://unsafe.test/f"},
		{Source: scoped + line + "file:///temp/f"},
		{Source: scoped + line + "https://user@unsafe.test/f"},
		{Source: "[Map Local]\n" + line + asset},
		{Source: scoped + line + asset, Files: map[string][]byte{asset: make([]byte, 1<<20+1)}},
		{Source: scoped + strings.Repeat(line+asset+"\n", 5), Files: map[string][]byte{asset: make([]byte, 1<<20)}},
	} {
		if _, err := parseExternalModule(in); err == nil {
			t.Fatal("accepted unsafe or oversized resource")
		}
	}
}

func TestImportHeaderOperations(t *testing.T) {
	out, tls, _ := importedModuleForTest(t, moduleInput{Source: `[MITM]
hostname=api.test
[Header Rewrite]
http-request ^https://api.test/ header-add X-Tag "example value"
http-response ^https://api.test/ header-del X-Old
^https://api.test/ response-header-replace-regex X-Server "v(.*)" "new-$1"
^https://api.test/ request-header-replace A b C d
[URL Rewrite]
^https://api.test/drop - reject-drop
^https://api.test/pixel - reject-tinygif
`})
	if len(out.Warnings) > 0 || len(tls.Rules) != 7 || tls.Rules[0].New != "example value" || tls.Rules[2].Old != "v(.*)" || !strings.Contains(out.YAML, "operation: delete") || !strings.Contains(out.YAML, "continue: true") {
		t.Fatalf("%+v", out)
	}
}

func TestImportQXExpressionSyntax(t *testing.T) {
	out, tls, _ := importedModuleForTest(t, moduleInput{Source: `hostname=api.test
^https://api.test/json url jsonjq-response-body .message = "read me"
^https://api.test/post url request-body original value request-body newer value
^https://api.test/get url request-header X-Test: (.*) request-header X-New: $1
^https://api.test/get url response-body obsolete response-body
`})
	if len(out.Warnings) != 0 || len(tls.Rules) != 4 || tls.Rules[0].New != `.message = "read me"` || tls.Rules[1].Old != "original value" || tls.Rules[1].New != "newer value" ||
		tls.Rules[2].Old != "X-Test: (.*)" || tls.Rules[2].New != "X-New: $1" || tls.Rules[3].New != "" {
		t.Fatalf("%+v", out)
	}
}
