package libmihomo

import (
	"encoding/json"
	"os"
	"sync"

	"github.com/metacubex/mihomo/log"
)

// RuntimeSettings mirrors the on-disk shape of the host app's
// runtime_settings.json. The host writes whenever the user toggles a
// preference or changes the active profile; the Go core re-reads on every
// Start / Reload, so changes propagate without anyone shuttling values
// through the extension's IPC.
//
// Field tags must match Library/Stores/RuntimeSettings.swift's `Snapshot`. Add
// fields here AND in the Swift type — the JSON is the contract.
type RuntimeSettings struct {
	// UUID string of the currently selected profile. Empty on a fresh
	// install (no profile picked yet); Start returns a "no profile
	// selected" error in that case so the host UI can prompt the user.
	ActiveProfileID string `json:"activeProfileID"`
	// Opt-out switch for mihomo's loopback HTTP controller and Web UI.
	// Defaults to true (see defaultSettings) so a fresh install — or a
	// missing / unreadable runtime_settings.json — starts with no
	// browser-facing listener. Mirrors the Swift Snapshot default.
	DisableExternalController bool `json:"disableExternalController"`
	// Opt-in LocalDevVPN address handling. Defaults off to avoid claiming
	// 10.7.0.1 when it belongs to the user's LAN or another VPN.
	EnableLocalDevVPNLoopback bool `json:"enableLocalDevVPNLoopback"`
	// Opt-in loopback-only scope. The Swift tunnel provider installs only the
	// 10.7.0.1 route and no DNS / IPv6 settings for such a session; the Go
	// side still needs the loopback address, because connections to the
	// device's LocalDevVPN address must terminate here. Defaults to false.
	LoopbackOnlyMode bool `json:"loopbackOnlyMode"`
	// Opt-in iOS status bar badge hiding. The Swift tunnel provider reads
	// this directly and excludes 0.0.0.0/31 and ::/127 from the tunnel at
	// startup; the Go side mirrors the field only so the JSON contract
	// stays complete. Defaults to false.
	HideVPNIcon bool `json:"hideVPNIcon"`
	// Master switch for the node latency checks mihomo starts on its own:
	// the background round at startup / reload and the periodic rounds on
	// the intervals the profile configures. Defaults to true so a fresh
	// install keeps the behaviour the profile asks for; manual tests via
	// the controller API and the dial-failure recovery check are
	// unaffected either way. Mirrors the Swift Snapshot default.
	EnableAutoLatencyTest bool `json:"enableAutoLatencyTest"`
	// Minimum severity for recorded events, using the App’s integer encoding.
	LogLevel int `json:"logLevel"`
}

func defaultSettings() RuntimeSettings {
	return RuntimeSettings{
		DisableExternalController: true,
		EnableLocalDevVPNLoopback: false,
		LoopbackOnlyMode:          false,
		HideVPNIcon:               false,
		EnableAutoLatencyTest:     true,
		LogLevel:                  int(log.WARNING),
	}
}

var settingsPath atomicString
var refreshSettingsMu sync.Mutex

func init() {
	log.SetRecordingLevel(log.WARNING)
}

// GetRecordingLogLevel returns the app-selected minimum severity for Swift
// and Go log writers in this process.
func GetRecordingLogLevel() int {
	return int(log.Level())
}

// Serialize reads and writes so a slower read of an older snapshot cannot
// replace a newer threshold when a reload races a log-level refresh.
func refreshRecordingLogLevel() RuntimeSettings {
	refreshSettingsMu.Lock()
	defer refreshSettingsMu.Unlock()
	settings := loadSettings()
	log.SetRecordingLevel(log.LogLevel(settings.LogLevel))
	return settings
}

// SetRuntimeSettingsPath tells the Go core where the host app's
// runtime_settings.json lives. Pass the App Group container path. Calling
// with "" disables the reader — Start / Reload then fall back to
// defaultSettings() and an empty active profile (Start fails fast).
func SetRuntimeSettingsPath(path string) {
	settingsPath.Store(path)
	refreshRecordingLogLevel()
}

// loadSettings reads runtime_settings.json. A missing file or parse error
// returns defaultSettings() rather than an error: a fresh install must be
// able to call Start before the host app has written anything, and a
// partial / corrupt file shouldn't prevent the tunnel from coming up
// (Start fails later with a more specific "no active profile" error if
// the active id is empty).
func loadSettings() RuntimeSettings {
	s := defaultSettings()
	path := settingsPath.Load()
	if path == "" {
		return s
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return s
	}
	_ = json.Unmarshal(data, &s)
	if s.LogLevel < int(log.DEBUG) || s.LogLevel > int(log.SILENT) {
		s.LogLevel = int(log.WARNING)
	}
	return s
}
