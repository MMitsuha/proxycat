package libmihomo

import (
	"encoding/json"
	"slices"
	"strings"
	"testing"

	"github.com/metacubex/mihomo/config"
)

func TestCompiledImpactUsesExpandedDomains(t *testing.T) {
	source := strings.Replace(sampleModule, "domain: [example.test]", "domain: ['{{message}}']", 1)
	data, _ := json.Marshal(moduleInput{Source: source, Values: map[string]string{"message": "site.example"}})
	var result moduleOutput
	if err := json.Unmarshal([]byte(CompileModule(string(data))), &result); err != nil || result.Impact == nil {
		t.Fatalf("impact unavailable: %v %s", err, result.Error)
	}
	i := result.Impact
	if i.JobCount != 1 || i.RuleCount != 1 || len(i.Scopes) != 1 || !slices.Equal(i.Scopes[0].Domains, []string{"site.example"}) {
		t.Fatalf("impact: %+v", i)
	}
}

func TestImpactPreservesSeparatePorts(t *testing.T) {
	_, scopes, err := compileModule(moduleInput{Source: sampleModule})
	if err != nil {
		t.Fatal(err)
	}
	scopes[0].AdditionalScopes = []config.MitmPortScope{{Port: 8443, Domains: []string{"second.example"}, Exclude: []string{"skip.example"}}}
	i := describeModuleImpact(scopes, moduleRoutes{hosts: map[string]string{"aliased.example": "private.example"}})
	data, _ := json.Marshal(i)
	if len(i.Scopes) != 2 || i.RuleCount != 1 || i.Scopes[1].Ports[0] != 8443 || i.Scopes[1].Exclude[0] != "skip.example" || strings.Contains(string(data), "private.example") || strings.Contains(string(data), "null") {
		t.Fatal(string(data))
	}
}
