package libmihomo

import (
	"fmt"
	"strconv"
	"strings"

	"github.com/metacubex/mihomo/config"
)

type modulePanel struct {
	Name      string `json:"name" yaml:"name"`
	Title     string `json:"title" yaml:"title"`
	Content   string `json:"content" yaml:"content"`
	Icon      string `json:"icon" yaml:"icon"`
	IconColor string `json:"iconColor" yaml:"icon-color"`
	Job       string `json:"job" yaml:"job"`
	Interval  int    `json:"interval" yaml:"interval"`
}

func (m *moduleImporter) panel(line string) {
	name, fields, ok := strings.Cut(line, "=")
	opts := moduleOptions(fields)
	name = strings.TrimSpace(name)
	if !ok || name == "" || (opts["title"] == "" && opts["content"] == "" && opts["script-name"] == "") {
		m.warn("invalid panel")
		return
	}
	interval, _ := strconv.Atoi(opts["update-interval"])
	m.out.Panels = append(m.out.Panels, modulePanel{Name: name, Title: opts["title"], Content: strings.ReplaceAll(opts["content"], `\n`, "\n"), Icon: opts["icon"], IconColor: opts["icon-color"], Job: opts["script-name"], Interval: interval})
}

func linkModulePanels(out *moduleOutput, block *config.RawMitm, scripts map[string]string) error {
	if len(out.Panels) > 32 {
		return fmt.Errorf("module exceeds 32 panels")
	}
	seen := make(map[string]bool)
	for i := range out.Panels {
		p := &out.Panels[i]
		p.Name = strings.TrimSpace(p.Name)
		if p.Name == "" || seen[p.Name] || len(p.Name) > 256 || len(p.Title) > 1024 || len(p.Content) > 64<<10 {
			return fmt.Errorf("invalid or duplicate panel at index %d", i)
		}
		seen[p.Name] = true
		if p.Interval > 0 {
			p.Interval = max(60, min(86400, p.Interval))
		} else {
			p.Interval = 0
		}
		if p.Job == "" {
			continue
		}
		found := false
		if block != nil {
			for j := range block.Jobs {
				job := &block.Jobs[j]
				if job.Name == p.Job && (job.Kind == "generic" || job.Kind == "panel" || job.Kind == "") && job.Cron == "" && (job.Enabled == nil || *job.Enabled) {
					job.Kind = "panel"
					found = true
					break
				}
			}
		}
		if !found && len(scripts) >= len(out.ScriptURLs) {
			out.Warnings = append(out.Warnings, fmt.Sprintf("Panel %q: unavailable script %q", p.Name, p.Job))
			p.Job = ""
			p.Interval = 0
		}
	}
	return nil
}
