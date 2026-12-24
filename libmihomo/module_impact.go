package libmihomo

import (
	"maps"
	"slices"

	"github.com/metacubex/mihomo/config"
)

// This projection is only built for the offline editor. Never expose script
// sources, arguments, job contents, or host mapping targets in the summary.
type moduleImpact struct {
	Scopes          []impactScope `json:"scopes"`
	Bypass          []string      `json:"bypass"`
	RuleCount       int           `json:"ruleCount"`
	ScriptRuleCount int           `json:"scriptRuleCount"`
	JobCount        int           `json:"jobCount"`
	RouteCount      int           `json:"routeCount"`
	HostOverrides   []string      `json:"hostOverrides"`
}

type impactScope struct {
	Domains  []string `json:"domains"`
	Exclude  []string `json:"exclude"`
	Ports    []uint16 `json:"ports"`
	AllPorts bool     `json:"allPorts"`
	HTTPOnly bool     `json:"httpOnly"`
}

func describeModuleImpact(modules []config.RawMitm, routes moduleRoutes) *moduleImpact {
	out := &moduleImpact{
		Scopes: []impactScope{}, Bypass: []string{},
		RouteCount:    len(routes.pre) + len(routes.rules),
		HostOverrides: slices.Sorted(maps.Keys(routes.hosts)),
	}
	if out.HostOverrides == nil {
		out.HostOverrides = []string{}
	}
	for _, m := range modules {
		out.Bypass = append(out.Bypass, m.Bypass...)
		out.JobCount += len(m.Jobs)
		if len(m.Rules) == 0 {
			continue
		}
		out.RuleCount += len(m.Rules)
		for _, rule := range m.Rules {
			if rule.Script != "" {
				out.ScriptRuleCount++
			}
		}
		add := func(domains, exclude []string, ports []uint16, all bool) {
			out.Scopes = append(out.Scopes, impactScope{
				Domains: append([]string{}, domains...), Exclude: append([]string{}, exclude...),
				Ports: append([]uint16{}, ports...), AllPorts: all, HTTPOnly: m.HTTPOnly,
			})
		}
		add(m.Domain, m.ExcludeDomain, m.Ports, m.AllPorts)
		for _, extra := range m.AdditionalScopes {
			add(extra.Domains, extra.Exclude, []uint16{extra.Port}, false)
		}
	}
	return out
}
