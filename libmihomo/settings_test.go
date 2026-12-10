package libmihomo

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/metacubex/mihomo/adapter/provider"
)

// resetSettingsPath restores the process-wide runtime-settings path so a
// test never leaks its temporary file into another test's Start / Reload.
func resetSettingsPath(t *testing.T) {
	t.Helper()
	SetRuntimeSettingsPath("")
	t.Cleanup(func() { SetRuntimeSettingsPath("") })
}

// A fresh install has no runtime_settings.json yet: Start / Reload must
// use the same posture the host app ships, with mihomo's loopback HTTP
// controller and Web UI unbound until the user opts in.
func TestLoadSettingsDefaultsToDisabledWebController(t *testing.T) {
	resetSettingsPath(t)
	if !loadSettings().DisableExternalController {
		t.Fatal("expected disableExternalController to default to true")
	}
	if loadSettings().EnableLocalDevVPNLoopback {
		t.Fatal("expected LocalDevVPN loopback to default to false")
	}
}

func TestLoadSettingsKeepsWebControllerDisabledWhenFileIsMissing(t *testing.T) {
	resetSettingsPath(t)
	SetRuntimeSettingsPath(filepath.Join(t.TempDir(), "runtime_settings.json"))
	if !loadSettings().DisableExternalController {
		t.Fatal("expected a missing runtime_settings.json to keep the Web controller disabled")
	}
}

// Only the default changed: a user who turned the controller on keeps the
// persisted value.
func TestLoadSettingsHonorsExplicitlyEnabledWebController(t *testing.T) {
	resetSettingsPath(t)
	path := filepath.Join(t.TempDir(), "runtime_settings.json")
	payload := []byte(`{"activeProfileID":"7d444840-9dc0-11d1-b245-5ffdce74fad2","disableExternalController":false}`)
	if err := os.WriteFile(path, payload, 0o600); err != nil {
		t.Fatal(err)
	}
	SetRuntimeSettingsPath(path)

	settings := loadSettings()
	if settings.DisableExternalController {
		t.Fatal("expected an explicit false to enable the Web controller")
	}
	if settings.ActiveProfileID != "7d444840-9dc0-11d1-b245-5ffdce74fad2" {
		t.Fatalf("active profile id = %q", settings.ActiveProfileID)
	}
}

func TestLoadSettingsHonorsLocalDevVPNLoopbackSetting(t *testing.T) {
	resetSettingsPath(t)
	path := filepath.Join(t.TempDir(), "runtime_settings.json")
	payload := []byte(`{"enableLocalDevVPNLoopback":true}`)
	if err := os.WriteFile(path, payload, 0o600); err != nil {
		t.Fatal(err)
	}
	SetRuntimeSettingsPath(path)
	if !loadSettings().EnableLocalDevVPNLoopback {
		t.Fatal("expected explicit LocalDevVPN loopback opt-in to be preserved")
	}
}

// Loopback-only mode is a second opt-in switch over the same address; a
// fresh install stores neither.
func TestLoadSettingsDefaultsLoopbackOnlyModeDisabled(t *testing.T) {
	resetSettingsPath(t)
	if loadSettings().LoopbackOnlyMode {
		t.Fatal("expected loopbackOnlyMode to default to false")
	}
}

func TestLoadSettingsHonorsLoopbackOnlyModeOptIn(t *testing.T) {
	resetSettingsPath(t)
	path := filepath.Join(t.TempDir(), "runtime_settings.json")
	payload := []byte(`{"loopbackOnlyMode":true}`)
	if err := os.WriteFile(path, payload, 0o600); err != nil {
		t.Fatal(err)
	}
	SetRuntimeSettingsPath(path)
	if !loadSettings().LoopbackOnlyMode {
		t.Fatal("expected explicit loopbackOnlyMode opt-in to be preserved")
	}
}

func TestLoadSettingsDefaultsHideVPNIconDisabled(t *testing.T) {
	resetSettingsPath(t)
	if loadSettings().HideVPNIcon {
		t.Fatal("expected hideVPNIcon to default to false")
	}
}

func TestLoadSettingsHonorsHideVPNIconOptIn(t *testing.T) {
	resetSettingsPath(t)
	path := filepath.Join(t.TempDir(), "runtime_settings.json")
	payload := []byte(`{"hideVPNIcon":true}`)
	if err := os.WriteFile(path, payload, 0o600); err != nil {
		t.Fatal(err)
	}
	SetRuntimeSettingsPath(path)
	if !loadSettings().HideVPNIcon {
		t.Fatal("expected explicit hideVPNIcon opt-in to be preserved")
	}
}

// A fresh install keeps the behaviour the profile config asks for: mihomo
// still runs its own node latency checks until the user opts out.
func TestLoadSettingsDefaultsAutoLatencyTestEnabled(t *testing.T) {
	resetSettingsPath(t)
	if !loadSettings().EnableAutoLatencyTest {
		t.Fatal("expected auto latency test to default to enabled")
	}
}

func TestLoadSettingsHonorsAutoLatencyTestOptOut(t *testing.T) {
	resetSettingsPath(t)
	path := filepath.Join(t.TempDir(), "runtime_settings.json")
	payload := []byte(`{"enableAutoLatencyTest":false}`)
	if err := os.WriteFile(path, payload, 0o600); err != nil {
		t.Fatal(err)
	}
	SetRuntimeSettingsPath(path)
	if loadSettings().EnableAutoLatencyTest {
		t.Fatal("expected explicit auto latency test opt-out to be preserved")
	}
}

// Start / Reload mirror the persisted switch into the core's provider
// package before the new configuration is applied, so the scheduled
// probes respect it from the first Initial() round.
func TestPrepareConfigAppliesAutoLatencyTestSetting(t *testing.T) {
	resetSettingsPath(t)
	t.Cleanup(func() { provider.SetAutoLatencyTestEnabled(true) })

	path := filepath.Join(t.TempDir(), "runtime_settings.json")
	payload := []byte(`{"enableAutoLatencyTest":false}`)
	if err := os.WriteFile(path, payload, 0o600); err != nil {
		t.Fatal(err)
	}
	SetRuntimeSettingsPath(path)

	if _, err := prepareConfig([]byte("log-level: silent\n"), loadSettings()); err != nil {
		t.Fatal(err)
	}
	if provider.AutoLatencyTestEnabled() {
		t.Fatal("expected prepareConfig to disable the auto latency test")
	}

	enabled := defaultSettings()
	enabled.EnableAutoLatencyTest = true
	if _, err := prepareConfig([]byte("log-level: silent\n"), enabled); err != nil {
		t.Fatal(err)
	}
	if !provider.AutoLatencyTestEnabled() {
		t.Fatal("expected prepareConfig to re-enable the auto latency test")
	}
}

func TestProfileLogLevelUsesRuntimeSetting(t *testing.T) {
	resetSettingsPath(t)
	path := filepath.Join(t.TempDir(), "settings.json")
	for _, tt := range []struct {
		snapshot string
		want     int
	}{
		{`{}`, 2},
		{`{"logLevel":0}`, 0},
		{`{"logLevel":1}`, 1},
		{`{"logLevel":2}`, 2},
		{`{"logLevel":3}`, 3},
		{`{"logLevel":4}`, 4},
		{`{"logLevel":100}`, 2},
		{`{"logLevel":-1}`, 2},
	} {
		t.Run(tt.snapshot, func(t *testing.T) {
			if err := os.WriteFile(path, []byte(tt.snapshot), 0600); err != nil {
				t.Fatal(err)
			}
			SetRuntimeSettingsPath(path)
			cfg, err := prepareConfig([]byte("log-level: silent\n"), loadSettings())
			if err != nil {
				t.Fatal(err)
			}
			if got := int(cfg.General.LogLevel); got != tt.want {
				t.Errorf("effective profile level = %d, want %d", got, tt.want)
			}
		})
	}
}
