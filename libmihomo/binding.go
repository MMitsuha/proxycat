// Package libmihomo is the gomobile-bind surface used by the iOS app and
// Network Extension. Every exported symbol must use only types gomobile
// supports: primitives, byte slices, strings, error, and named structs of
// those. No interfaces (besides callbacks declared here), no channels, no
// generics across the boundary.
//
// Design note: this wrapper owns ALL runtime state. The host app and the
// extension only tell us where the App-Group container lives (via the
// Set*Path setters); we read profile YAML and runtime settings ourselves.
// The Network Extension is intentionally a thin shim — every Start /
// Reload re-reads everything fresh from disk so a setting toggled in the
// host UI takes effect on the next Reload without anyone shuttling
// values through NEPacketTunnelProvider's option dictionary. Host-side
// reload / log-level commands ride the gRPC command service instead.
package libmihomo

import (
	"bytes"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"net/netip"
	"os"
	"path/filepath"
	"runtime"
	runtimeDebug "runtime/debug"
	"slices"
	"strings"
	"sync"
	"sync/atomic"

	"github.com/metacubex/mihomo/adapter/provider"
	"github.com/metacubex/mihomo/component/ca"
	"github.com/metacubex/mihomo/component/geodata"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/hub"
	"github.com/metacubex/mihomo/hub/executor"
	"github.com/metacubex/mihomo/log"
)

// TunnelMTU is shared by NEPacketTunnelNetworkSettings and the Go packet reader.
const TunnelMTU = 1500

// Virtual TUN addresses installed in fd-mode. They MUST match the
// NEPacketTunnelNetworkSettings configured by PacketTunnelProvider so
// gvisor's netstack recognises incoming packets as locally addressed.
var (
	tunInet4           = netip.MustParsePrefix("198.18.0.1/16")
	tunInet6           = netip.MustParsePrefix("fd00:7f::1/64")
	iosLoopbackAddress = netip.MustParseAddr("10.7.0.1")
)

var (
	startMu   sync.Mutex
	started   atomic.Bool
	pendingFd int32
	// Fixed for a tunnel session so changes take effect only after reconnect,
	// including across unrelated hot reloads.
	sessionIOSLoopbackEnabled atomic.Bool

	homeDir              atomicString
	socketPath           atomicString
	controllerSocketPath atomicString
	profilesDir          atomicString
	profileIndexPath     atomicString
)

// errMihomoNotStarted is returned by Reload when the core hasn't been
// brought up yet. Sentinel so command_server.go can map it to a precise
// gRPC status code (FailedPrecondition) via errors.Is — matching on the
// error message text would silently degrade if the wording changed.
var errMihomoNotStarted = errors.New("mihomo not started")

// SetCommandSocketPath chooses where the gRPC command server listens.
// Must point at a path inside an App Group container so the host app
// can connect. Pass "" to disable the server. Call before Start.
func SetCommandSocketPath(path string) {
	socketPath.Store(path)
}

// SetControllerSocketPath chooses where mihomo's REST controller binds
// its Unix-domain listener. The command server's ControllerRequest RPC
// proxies native UI requests to this path to issue /proxies, /connections,
// /group/.../delay etc. without going through the loopback HTTP listener.
// Must point at a path inside an App Group container. Pass "" to leave
// the Unix listener off. Call before Start; mid-run changes take effect
// on the next Reload.
func SetControllerSocketPath(path string) {
	controllerSocketPath.Store(path)
}

// SetHomeDir tells mihomo where to keep cache.db, downloaded providers, the
// external UI, etc. On iOS the only writable path for the Network Extension
// is the App Group container; pass that here BEFORE Start. Calling after a
// successful Start has no effect on already-loaded files.
func SetHomeDir(path string) {
	homeDir.Store(path)
	C.SetHomeDir(path)
}

// EnsureMitmCertificate creates the local MITM root CA and private key
// if needed, validates the pair, and returns the certificate path.
// The host app uses this to launch iOS's certificate install flow before
// the Network Extension ever needs to intercept traffic.
func EnsureMitmCertificate() (string, error) {
	applyHomeDir()

	caPath := C.Path.RootCA()
	keyPath := C.Path.CAKey()
	if _, certErr := os.Stat(caPath); certErr == nil {
		if _, keyErr := os.Stat(keyPath); keyErr == nil {
			if _, loadErr := ca.LoadMitmAuthority(caPath, keyPath); loadErr == nil {
				return caPath, nil
			}
		}
	}

	if err := ca.GenerateAndSaveMitmCA(caPath, keyPath); err != nil {
		return "", err
	}
	return caPath, nil
}

// MitmTrustProbePEM returns a PEM chain for a synthetic leaf certificate
// signed by the local MITM CA. The host app evaluates this chain with
// iOS's SSL trust policy to determine whether the CA is actually trusted
// for HTTPS interception.
func MitmTrustProbePEM(host string) ([]byte, error) {
	applyHomeDir()

	host = strings.TrimSpace(host)
	if host == "" {
		host = "mitm.mihomo"
	}

	authority, err := ca.LoadMitmAuthority(C.Path.RootCA(), C.Path.CAKey())
	if err != nil {
		return nil, err
	}
	cert, err := authority.GetOrCreateCert(host)
	if err != nil {
		return nil, err
	}

	var buf bytes.Buffer
	for _, raw := range cert.Certificate {
		if err := pem.Encode(&buf, &pem.Block{Type: "CERTIFICATE", Bytes: raw}); err != nil {
			return nil, err
		}
	}
	return buf.Bytes(), nil
}

func applyHomeDir() {
	if hd := homeDir.Load(); hd != "" {
		C.SetHomeDir(hd)
	}
}

// SetProfilesDir tells the wrapper where the host app's `Profiles/`
// directory lives (containing one YAML per profile, named by the
// `fileName` field of each `index.json` entry). Combined with
// `SetProfileIndexPath` and `SetRuntimeSettingsPath` this lets Start /
// Reload resolve the active profile YAML on demand.
func SetProfilesDir(path string) {
	profilesDir.Store(path)
}

// SetProfileIndexPath tells the wrapper where the host app's profile
// catalog JSON lives. Decoupled from `SetProfilesDir` so the index
// can be relocated (or the filename centralised on the Swift side
// via `AppConfiguration.profileIndexFileName`) without baking the
// literal into the Go wrapper. Call before Start.
func SetProfileIndexPath(path string) {
	profileIndexPath.Store(path)
}

// profileEntry is the subset of Library/Profile.swift's `Profile` shape
// needed to resolve an active UUID to its YAML filename. Extra fields in
// the JSON are ignored by encoding/json so the host can keep evolving
// the schema without breaking us.
type profileEntry struct {
	ID       string `json:"id"`
	FileName string `json:"fileName"`
}

// loadActiveYAML walks the same disk layout the host app's
// `RuntimeSettings.loadActiveProfileContent` does: read the active
// profile UUID from runtime_settings.json, look it up in the Profiles
// index, return the YAML bytes.
//
// Errors are returned verbatim to the caller (Start / Reload). The
// command service's Reload RPC surfaces them via gRPC status so the
// host UI can show a precise message instead of "reload failed".
func loadActiveYAML(settings RuntimeSettings) ([]byte, error) {
	dir := profilesDir.Load()
	if dir == "" {
		return nil, fmt.Errorf("profiles directory not configured (call SetProfilesDir)")
	}
	indexPath := profileIndexPath.Load()
	if indexPath == "" {
		return nil, fmt.Errorf("profile index path not configured (call SetProfileIndexPath)")
	}
	id := strings.TrimSpace(settings.ActiveProfileID)
	if id == "" {
		return nil, fmt.Errorf("no active profile selected")
	}

	indexRaw, err := os.ReadFile(indexPath)
	if err != nil {
		return nil, fmt.Errorf("read profile index: %w", err)
	}
	var entries []profileEntry
	if err := json.Unmarshal(indexRaw, &entries); err != nil {
		return nil, fmt.Errorf("parse profile index: %w", err)
	}
	for _, e := range entries {
		if e.ID == id {
			yamlPath := filepath.Join(dir, e.FileName)
			data, err := readProfileYAML(yamlPath)
			if err != nil {
				return nil, fmt.Errorf("read profile yaml %s: %w", e.FileName, err)
			}
			return data, nil
		}
	}
	return nil, fmt.Errorf("active profile %s not found in index", id)
}

// Start brings the mihomo core up using the active profile YAML and
// runtime settings the host app has already written into the App-Group
// container. Required setup before this call: SetHomeDir,
// SetCommandSocketPath, SetRuntimeSettingsPath, SetProfilesDir,
// SetTunFd. SetMemoryLimit is optional but recommended.
//
// The Go side reads runtime settings itself instead of taking a YAML or
// options argument so the extension never has to forward host-app state.
func Start() error {
	startMu.Lock()
	defer startMu.Unlock()

	if started.Load() {
		return fmt.Errorf("mihomo already started")
	}
	sessionIOSLoopbackEnabled.Store(runtime.GOOS == "ios" && loopbackRequested(loadSettings()))

	startOOMKiller()
	if err := applyActiveConfig(); err != nil {
		sessionIOSLoopbackEnabled.Store(false)
		stopOOMKiller()
		return err
	}

	if path := socketPath.Load(); path != "" {
		if err := StartCommandServer(path); err != nil {
			log.Warnln("[command] start server: %v", err)
		}
	}
	started.Store(true)
	return nil
}

// Reload hot-swaps the running mihomo core with a fresh read of
// runtime_settings.json and the active profile YAML. Returns an error if
// the core isn't running (caller should fall back to Start) or if the
// on-disk state fails to load / parse.
//
// On iOS, the cached TUN fd from the original Start is reused — the new
// config has the same fd patched in before hub.ApplyConfig, and mihomo's
// listener.ReCreateTun short-circuits when the tun config is unchanged
// (so the kernel-supplied utun socket isn't disturbed). The OOM killer
// and gRPC command server keep running across the reload.
//
// Use this for any change the host wants the extension to pick up:
// profile switch, profile YAML edit, or runtime_settings.json toggle.
// iOS checks reload headroom while the existing configuration is still live.
func Reload() error {
	startMu.Lock()
	defer startMu.Unlock()

	if !started.Load() {
		return errMihomoNotStarted
	}
	return applyActiveConfig()
}

func applyActiveConfig() error {
	var before int64
	if coreReloadGuard != nil {
		before = MemoryUsage()
	}
	settings := refreshRecordingLogLevel()
	yaml, err := loadActiveYAML(settings)
	if err != nil {
		return err
	}
	return buildAndApplyConfig(before, func() (*config.Config, error) {
		return prepareConfig(yaml, settings)
	}, hub.ApplyConfig)
}

// Keep the matchers and footprint history for the last successful
// configuration across both native and REST reloads.
func buildAndApplyConfig(before int64, build func() (*config.Config, error), apply func(*config.Config)) error {
	finishMatchers := geodata.BeginMatcherUpdate()
	cfg, err := build()
	if err != nil {
		finishMatchers(false)
		runtimeDebug.FreeOSMemory()
		return err
	}

	var afterParse int64
	if coreReloadGuard != nil {
		afterParse = MemoryUsage()
	}
	apply(cfg)
	if coreReloadGuard != nil && before > 0 {
		coreReloadGuard.lastBuildBytes = max(0, max(afterParse, MemoryUsage())-before)
	}
	finishMatchers(true)
	runtimeDebug.FreeOSMemory()
	return nil
}

// prepareConfig parses the YAML and applies the iOS-specific overrides
// that every Start / Reload needs, layering runtime_settings.json
// (controller toggle, log level) on top of whatever the YAML carried.
// The caller drives the actual hub.ApplyConfig.
func prepareConfig(yamlConfig []byte, settings RuntimeSettings) (*config.Config, error) {
	applyHomeDir()
	// The auto-latency-test switch gates the core's own scheduled probes,
	// so it has to be in place before the new providers initialise.
	provider.SetAutoLatencyTestEnabled(settings.EnableAutoLatencyTest)

	raw, err := unmarshalMobileConfig(yamlConfig)
	if err != nil {
		return nil, err
	}
	// The extension uses mapping mode. Selecting it here avoids constructing
	// fake-IP pools and domain filters that would never serve a query.
	raw.DNS.EnhancedMode = C.DNSMapping
	raw.LogLevel = log.LogLevel(settings.LogLevel)
	cfg, err := parseReloadCandidate(raw, len(yamlConfig))
	if err != nil {
		return nil, err
	}

	applyControllerPolicy(cfg, settings.DisableExternalController)
	applyIOSDefaults(cfg)
	if fd := atomic.LoadInt32(&pendingFd); fd > 0 {
		applyTunFd(cfg, int(fd))
	}
	return cfg, nil
}

// A desktop profile can request the standard loader, which decodes the entire
// GeoIP/GeoSite database for a single lookup. Select the on-disk, per-list
// implementation before ParseRawConfig loads the rules.
func unmarshalMobileConfig(yamlConfig []byte) (*config.RawConfig, error) {
	raw, err := config.UnmarshalRawConfig(yamlConfig)
	if err != nil {
		return nil, err
	}
	if raw.GeodataLoader == "standard" {
		raw.GeodataLoader = "memconservative"
	}
	return raw, nil
}

// applyIOSDefaults asserts the few cfg fields that the YAML must not be
// allowed to override on iOS. Profile state is persisted to disk so the
// user's manual proxy selection survives reloads.
func applyIOSDefaults(cfg *config.Config) {
	cfg.DNS.Enable = true
	cfg.Profile.StoreSelected = true
	cfg.Profile.StoreFakeIP = true
}

// applyControllerPolicy wires the controller listeners up. The Unix
// listener is bound unconditionally (when a path is configured) because
// it carries the host app's native UI traffic — proxies/connections/etc.
// — and lives inside the App Group sandbox, so there is no loopback
// exposure for the user's toggle to mitigate.
//
// The user-facing toggle ("Disable Web Controller") gates only the HTTP
// loopback listener that the bundled metacubexd in-app web view
// connects to. Disabling it clears the HTTP/TLS/pipe forms so a YAML
// that asks for a controller can't sneak one back up. When enabled, we
// bind only to loopback and tighten CORS — mihomo's default permits any
// browser origin, which combined with the loopback listener would
// create a cross-site read primitive.
func applyControllerPolicy(cfg *config.Config, disabled bool) {
	cfg.Controller.ExternalControllerUnix = controllerSocketPath.Load()

	if disabled {
		cfg.Controller.ExternalController = ""
		cfg.Controller.ExternalControllerTLS = ""
		cfg.Controller.ExternalControllerPipe = ""
		cfg.Controller.ExternalUI = ""
		cfg.Controller.Secret = ""
		return
	}
	cfg.Controller.ExternalController = "127.0.0.1:9090"
	cfg.Controller.Secret = ""
	cfg.Controller.ExternalUI = "ui"
	cfg.Controller.Cors.AllowOrigins = []string{
		"http://127.0.0.1:*",
		"http://[::1]:*",
		"http://localhost:*",
	}
	cfg.Controller.Cors.AllowPrivateNetwork = false
}

// applyTunFd injects the kernel-supplied utun file descriptor and
// rewrites every Tun field that the YAML profile might have set.
// Routing/interface fields are cleared because NEPacketTunnelNetworkSettings
// owns those on iOS; the gvisor stack is forced because the "System"
// stack makes kernel socket calls the Network Extension entitlement
// doesn't permit. Inet4/Inet6 addresses must match what
// PacketTunnelProvider.configureNetworkSettings installs, otherwise the
// kernel utun delivers packets the virtual stack rejects.
func applyTunFd(cfg *config.Config, fd int) {
	cfg.General.Tun.Enable = true
	cfg.General.Tun.FileDescriptor = fd
	cfg.General.Tun.Device = "" // don't try to open by name
	cfg.General.Tun.Stack = C.TunGvisor
	cfg.General.Tun.MTU = TunnelMTU
	// The Darwin batch reader holds a 512 KiB batch plus per-packet storage.
	// One read and inline delivery keep bursts out of userspace worker queues.
	cfg.General.Tun.RecvMsgX = false
	cfg.General.Tun.ProcessorsPerChannel = 1
	cfg.General.Tun.AutoRoute = false
	cfg.General.Tun.AutoDetectInterface = false
	cfg.General.Tun.AutoRedirect = false
	cfg.General.Tun.StrictRoute = false
	cfg.General.Interface = ""
	cfg.General.RoutingMark = 0
	cfg.General.Tun.Inet4Address = []netip.Prefix{tunInet4}
	cfg.General.Tun.Inet6Address = []netip.Prefix{tunInet6}
	if runtime.GOOS == "ios" && sessionIOSLoopbackEnabled.Load() {
		applyIOSLoopbackAddress(cfg, true)
	}
	// User-supplied route filters from the YAML are usually about
	// kernel routing on Linux/macOS — irrelevant in fd-mode.
	cfg.General.Tun.Inet4RouteAddress = nil
	cfg.General.Tun.Inet6RouteAddress = nil
	cfg.General.Tun.Inet4RouteExcludeAddress = nil
	cfg.General.Tun.Inet6RouteExcludeAddress = nil
	cfg.General.Tun.RouteAddress = nil
	cfg.General.Tun.RouteAddressSet = nil
	cfg.General.Tun.RouteExcludeAddress = nil
	cfg.General.Tun.RouteExcludeAddressSet = nil
}

// loopbackRequested reports whether a session must terminate connections
// to the device's LocalDevVPN address (10.7.0.1) locally. Loopback-only
// mode implies the route, so either switch is enough.
func loopbackRequested(settings RuntimeSettings) bool {
	return settings.EnableLocalDevVPNLoopback || settings.LoopbackOnlyMode
}

// applyIOSLoopbackAddress makes connections to the device's LocalDevVPN
// address terminate on the device when the iOS session opted in.
// Upstream mihomo's loopback-address support handles TCP in the gvisor
// stack; UDP behavior is unchanged.
func applyIOSLoopbackAddress(cfg *config.Config, enabled bool) {
	if !enabled {
		return
	}
	addresses := cfg.General.Tun.LoopbackAddress
	if !slices.Contains(addresses, iosLoopbackAddress) {
		cfg.General.Tun.LoopbackAddress = append(addresses, iosLoopbackAddress)
	}
}

// Stop halts mihomo cleanly. Safe to call multiple times.
func Stop() {
	startMu.Lock()
	defer startMu.Unlock()

	if !started.Load() {
		sessionIOSLoopbackEnabled.Store(false)
		return
	}
	StopCommandServer()
	stopOOMKiller()
	// Defensive: the host app should also call StopLogFile from
	// stopTunnel, but flushing here ensures the on-disk log is
	// well-formed even if Stop() is reached on an unexpected path.
	StopLogFile()
	executor.Shutdown()
	geodata.ClearGeoSiteCache()
	geodata.ClearGeoIPCache()
	// Clear the cached fd. iOS may reuse the same integer for an
	// unrelated descriptor on the next session — binding mihomo to a
	// stale fd silently drops every packet.
	atomic.StoreInt32(&pendingFd, 0)
	started.Store(false)
	sessionIOSLoopbackEnabled.Store(false)
	if coreReloadGuard != nil {
		coreReloadGuard.lastBuildBytes = 0
	}
}

// SetTunFd installs a TUN file descriptor obtained from
// NEPacketTunnelProvider. Must be called before Start. Pass 0 to clear.
//
// On iOS the fd ownership belongs to the kernel-supplied utun socket; we
// don't dup or close it here.
func SetTunFd(fd int) error {
	atomic.StoreInt32(&pendingFd, int32(fd))
	return nil
}

// Validate parses the YAML and reports the first parse / semantic error,
// without applying anything. Returns nil when the config is acceptable.
//
// Mihomo's parser is lenient — it tolerates unknown keys and fills in
// missing fields with defaults — so a successful Validate doesn't promise
// the proxy will actually connect, only that the file is loadable.
//
// Used by the profile editor to validate user input before saving;
// unrelated to the disk-loading path Start / Reload follow.
func Validate(yamlConfig []byte) error {
	if len(yamlConfig) == 0 {
		return fmt.Errorf("config is empty")
	}

	startMu.Lock()
	defer startMu.Unlock()
	applyHomeDir()
	finishMatchers := geodata.BeginMatcherUpdate()
	defer finishMatchers(false)

	raw, err := unmarshalMobileConfig(yamlConfig)
	if err != nil {
		return err
	}
	// Validation runs in the host app. Use in-memory fake-IP pools so the
	// parser cannot hold the tunnel's cache.db lock when iOS suspends us.
	raw.Profile.StoreFakeIP = false
	_, err = config.ParseRawConfig(raw)
	return err
}

// Wrapper-level build identifiers. Populated by `go build -ldflags -X` at
// xcframework build time (see scripts/build-libmihomo.sh). Empty when
// running tests / `go run` without the script.
var (
	wrapperBuildTime = "unknown"
	wrapperBuildTag  = "with_gvisor"
	mihomoCommit     = "unknown"
	wrapperCommit    = "unknown"
)

// VersionInfo holds build-time identifying information about the embedded
// mihomo core and its Go runtime. Reported on the Settings → Diagnostics
// screen so users can attach it to bug reports.
type VersionInfo struct {
	// Mihomo's semantic version (constant.Version, e.g. "1.10.0").
	Mihomo string
	// constant.BuildTime — set by the mihomo build, "unknown time"
	// when built from a plain `go build`.
	MihomoBuildTime string
	// Mihomo upstream commit hash, captured by the build script from
	// the local mihomo checkout.
	MihomoCommit string
	// Time the xcframework itself was assembled.
	WrapperBuildTime string
	// Wrapper repo commit hash captured by the build script from the
	// outer proxycat checkout (distinct from MihomoCommit, which tracks
	// the embedded mihomo submodule).
	WrapperCommit string
	// Build tags used when compiling (e.g. "with_gvisor").
	BuildTags string
	// Go runtime / compiler version, e.g. "go1.26.2".
	Go string
	// GOOS/GOARCH the Go runtime was built for.
	Platform string
	// Whether mihomo's "Meta" extensions (constant.Meta) are compiled
	// in. Always true for our builds; surfaced for completeness.
	Meta bool
}

// Version returns build identification for the embedded core.
func Version() *VersionInfo {
	return &VersionInfo{
		Mihomo:           C.Version,
		MihomoBuildTime:  C.BuildTime,
		MihomoCommit:     mihomoCommit,
		WrapperBuildTime: wrapperBuildTime,
		WrapperCommit:    wrapperCommit,
		BuildTags:        wrapperBuildTag,
		Go:               runtime.Version(),
		Platform:         runtime.GOOS + "/" + runtime.GOARCH,
		Meta:             C.Meta,
	}
}
