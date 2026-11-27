// Package mobile is the gomobile entry point of the core: the Android app
// (and later other app shells) starts and stops the same daemon the
// desktop binary runs, with the data folder the app chooses. The app then
// talks to it through the dashboard's HTTP API on loopback, as the desktop
// tray does.
//
// Build: gomobile bind -target=android -androidapi 24 -o ../app/android/app/libs/core.aar ./mobile
package mobile

import (
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/armanlife/arman-vpn-client/core/internal/config"
	"github.com/armanlife/arman-vpn-client/core/internal/logx"
	"github.com/armanlife/arman-vpn-client/core/internal/netstate"
	"github.com/armanlife/arman-vpn-client/core/internal/securefile"
	"github.com/armanlife/arman-vpn-client/core/internal/service"
	"github.com/armanlife/arman-vpn-client/core/internal/tun"
)

var (
	mu      sync.Mutex
	running *service.Daemon
	done    chan struct{}
	// tunConfigFile is hev-socks5-tunnel's configuration (TunConfig).
	tunConfigFile string
	// tokenFile is the path to the local API auth token written by Run.
	tokenFile string
	// baseDataDir stores the resolved data directory path for diagnostics.
	baseDataDir string
	// stopErr and stoppedAt are why and when the daemon last stopped by
	// itself (Run returned without Stop).
	stopErr   error
	stoppedAt time.Time
)

// restartPause is how soon after stopping by itself the core may start
// again: the app asks to start it on every poll, and a start that fails
// at once (its port taken) would otherwise loop.
const restartPause = 5 * time.Second

// What hev-socks5-tunnel waits for (tun2socksConfig), in milliseconds.
const (
	// tunConnectTimeout bounds a connection through the proxy, which may first
	// wake and connect to Mozilla.
	tunConnectTimeout = 30_000
	// tunIdleTimeout closes a TCP connection that carried nothing for a day: an
	// app's long quiet connection (a messenger's) stays, as the proxy has no
	// limit of its own (config.IdleTimeout). hev's default is 5 minutes.
	tunIdleTimeout = 24 * 60 * 60 * 1000
	// tunUDPIdleTimeout closes a UDP flow without packets for this long, as the
	// proxy does (udpFlowIdle).
	tunUDPIdleTimeout = 2 * 60 * 1000
)

// tunMaxSessions is how many connections and UDP flows hev-socks5-tunnel keeps.
// Beyond it the one idle longest ends, before the core's TUN listener reaches its
// limit (service.tunMaxConnections) and refuses the new one: a flow refused by
// the VPN's rule takes a place until tunUDPIdleTimeout, and an app sending to
// many peers would otherwise fill them.
const tunMaxSessions = 3000

// Start runs the daemon with its data in dataDir (created when missing),
// with the proxy on or off (SetOn). It returns once the daemon is started;
// Run continues in the background.
func Start(dataDir string, on bool) error {
	mu.Lock()
	defer mu.Unlock()
	if running != nil {
		return errors.New("already running")
	}
	if stopErr != nil && time.Since(stoppedAt) < restartPause {
		return fmt.Errorf("the core stopped a moment ago: %w", stopErr)
	}
	paths, err := service.ResolveDataPaths(dataDir)
	if err != nil {
		return err
	}
	// The token of an earlier run would let the app trust whatever answers
	// on the API port before this run has bound it; Run writes a new one
	// once it has.
	_ = os.Remove(paths.LocalToken)
	tokenFile = paths.LocalToken
	baseDataDir = paths.Dir
	tunConfigFile = filepath.Join(paths.Dir, "tun2socks.yml")
	_ = os.Remove(tunConfigFile)
	// What the app's in-app updates of 1.0.6 downloaded: nothing removes it
	// now that the app no longer installs updates.
	_ = os.RemoveAll(filepath.Join(paths.Dir, "update"))
	if err := useAndroidRoots(paths.Dir); err != nil {
		return err
	}
	if err := neverSleep(paths.Config); err != nil {
		return err
	}
	d, err := service.NewDaemon(paths, false)
	if err != nil {
		return err
	}
	// Each user gets its own listener, protected by its local token.
	d.UsePrivateDashboard()
	if !on {
		d.Off()
	}
	running, done = d, make(chan struct{})
	stopErr = nil
	finished := done
	go func() {
		defer close(finished)
		err := d.Run()
		// Run ended by itself (it could not start, for one): the core no
		// longer runs, so Running says so and Start may try again after
		// restartPause.
		mu.Lock()
		if running == d {
			running, done = nil, nil
			if err == nil {
				err = errors.New("the service ended")
			}
			stopErr, stoppedAt = err, time.Now()
			logx.Error("the core stopped err=%s", logx.Err(err))
		}
		mu.Unlock()
	}()
	return nil
}

// Stop shuts the daemon down and waits for it (bounded by the daemon).
func Stop() {
	StopTun()
	mu.Lock()
	d, finished := running, done
	running, done = nil, nil
	mu.Unlock()
	if d == nil {
		return
	}
	d.Shutdown()
	<-finished
}

// SetOn turns the proxy on or off; the daemon and its API keep running.
func SetOn(on bool) {
	mu.Lock()
	d := running
	mu.Unlock()
	if d != nil {
		d.SetOn(on)
	}
}

// Connect turns the proxy on and tries to reach Mozilla within a minute.
func Connect() {
	mu.Lock()
	d := running
	mu.Unlock()
	if d != nil {
		d.Connect()
	}
}

// IsOn reports whether the proxy is on; false once the core gave up a
// connect, which the app then turns off with its VPN.
func IsOn() bool {
	mu.Lock()
	d := running
	mu.Unlock()
	return d != nil && d.IsOn()
}

// ConnectPending keeps the notification in its connecting state
// during the core's explicit connection attempts.
func ConnectPending() bool {
	mu.Lock()
	d := running
	mu.Unlock()
	return d != nil && d.ConnectPending()
}

// NetworkChanged tells the core about network changes: connected or
// not, after a change (Daemon.NetworkChanged). The state is kept even while
// no core runs, for the next one.
func NetworkChanged(connected bool) {
	mu.Lock()
	d := running
	mu.Unlock()
	if d != nil {
		d.NetworkChanged(connected)
		return
	}
	netstate.Report(connected)
}

// LastError is why the core last stopped by itself, or "".
func LastError() string {
	mu.Lock()
	defer mu.Unlock()
	if stopErr == nil {
		return ""
	}
	return stopErr.Error()
}

// DashboardAddress is the local API's address, or empty until it is ready.
func DashboardAddress() string {
	mu.Lock()
	d := running
	mu.Unlock()
	if d == nil {
		return ""
	}
	return d.PrivateDashboardAddress()
}

// DashboardToken returns the local API auth token once Run has written it, or "".
func DashboardToken() string {
	mu.Lock()
	f := tokenFile
	dir := baseDataDir
	mu.Unlock()
	if f != "" {
		if b, err := os.ReadFile(f); err == nil {
			if tok := strings.TrimSpace(string(b)); tok != "" {
				return tok
			}
		}
	}
	if dir != "" {
		if entries, err := os.ReadDir(dir); err == nil {
			for _, entry := range entries {
				if entry.IsDir() {
					continue
				}
				name := strings.ToLower(entry.Name())
				if strings.Contains(name, "token") {
					if b, err := os.ReadFile(filepath.Join(dir, entry.Name())); err == nil {
						if tok := strings.TrimSpace(string(b)); tok != "" {
							return tok
						}
					}
				}
			}
		}
	}
	return ""
}

// Diagnostics returns a human-readable diagnostic snapshot of the Go core.
func Diagnostics() string {
	mu.Lock()
	isRunning := running != nil
	f := tokenFile
	dir := baseDataDir
	var errMsg string
	if stopErr != nil {
		errMsg = stopErr.Error()
	}
	mu.Unlock()

	tok := DashboardToken()
	tokStatus := "EMPTY"
	if tok != "" {
		prefix := tok
		if len(prefix) > 6 {
			prefix = prefix[:6]
		}
		tokStatus = fmt.Sprintf("OK (len=%d, prefix=%s...)", len(tok), prefix)
	}

	var files []string
	if dir != "" {
		if entries, err := os.ReadDir(dir); err == nil {
			for _, e := range entries {
				files = append(files, e.Name())
			}
		}
	}

	return fmt.Sprintf(
		"CoreRunning=%v | LastError=%q | DashboardAddr=%q | ProxyAddr=%q | TokenFile=%q | Token=%s | DataFiles=[%s]",
		isRunning,
		errMsg,
		DashboardAddress(),
		ProxyAddress(),
		f,
		tokStatus,
		strings.Join(files, ", "),
	)
}

// DirectApps lists, one per line, the apps of the routing region that the
// VPN leaves out (Daemon.DirectApps).
func DirectApps() string {
	mu.Lock()
	d := running
	mu.Unlock()
	if d == nil {
		return ""
	}
	return strings.Join(d.DirectApps(), "\n")
}

// ExitCountry is the country code the traffic leaves from, or "" while it
// is unknown (Daemon.ExitCountry).
func ExitCountry() string {
	mu.Lock()
	d := running
	mu.Unlock()
	if d == nil {
		return ""
	}
	return d.ExitCountry()
}

// ProxyAddress is where apps on this phone reach the proxy, such as
// 127.0.0.1:10810 (Daemon.ProxyEndpoint); "" when the core does not run or
// its proxy does not listen (off, waiting, failed, restarting).
func ProxyAddress() string {
	mu.Lock()
	d := running
	mu.Unlock()
	if d == nil {
		return ""
	}
	addr, _, _ := d.ProxyEndpoint()
	return addr
}

// neverSleep sets proxy.idle_sleep to 0 in the config at path: the phone
// keeps its connection to Mozilla open while it is on (the user turned the
// whole phone's VPN on), and the app does not offer the setting there.
func neverSleep(path string) error {
	cfg, _, err := config.Load(path)
	if err != nil {
		return err
	}
	if cfg.Proxy.IdleSleep == 0 {
		return nil
	}
	cfg.Proxy.IdleSleep = 0
	return config.Save(path, cfg)
}

// Speed is the proxy's current speed in bytes per second, "down,up" (a
// few seconds' average); "0,0" while it is off.
func Speed() string {
	mu.Lock()
	d := running
	mu.Unlock()
	if d == nil {
		return "0,0"
	}
	down, up := d.Speed()
	return strconv.FormatInt(down, 10) + "," + strconv.FormatInt(up, 10)
}

// Running reports whether the daemon was started and not stopped.
func Running() bool {
	mu.Lock()
	defer mu.Unlock()
	return running != nil
}

// TunMTU is tun.mtu, the VPN interface's MTU the user chose, or 0 for the
// app's own.
func TunMTU() int32 {
	mu.Lock()
	defer mu.Unlock()
	if running == nil {
		return 0
	}
	return int32(running.TunMTU())
}

// TunConfig makes the VPN's way into the core, for a device of the given MTU.
func TunConfig(mtu int32) (string, error) {
	if m := TunMTU(); m > 0 {
		mtu = m
	}
	mu.Lock()
	defer mu.Unlock()
	d := running
	if d == nil {
		return "", errors.New("the core does not run")
	}
	addr, user, password, err := d.OpenTunListener()
	if err != nil {
		return "", err
	}
	config, err := tun2socksConfig(mtu, addr, user, password)
	if err != nil {
		return "", err
	}
	if err := securefile.WritePrivate(tunConfigFile, []byte(config)); err != nil {
		return "", err
	}
	return tunConfigFile, nil
}

// StopTun closes what TunConfig made; the app has stopped the library.
func StopTun() {
	mu.Lock()
	d, file := running, tunConfigFile
	mu.Unlock()
	if d != nil {
		d.CloseTunListener()
	}
	if file != "" {
		_ = os.Remove(file)
	}
}

// tun2socksConfig is the library's configuration.
func tun2socksConfig(mtu int32, listener, user, password string) (string, error) {
	host, port, err := net.SplitHostPort(listener)
	if err != nil {
		return "", err
	}
	network, netmask := tun.FakeNet()
	return fmt.Sprintf(`tunnel:
  mtu: %d
socks5:
  address: '%s'
  port: %s
  udp: udp
  pipeline: true
  username: '%s'
  password: '%s'
mapdns:
  address: 172.19.0.2
  port: 53
  network: %s
  netmask: %s
  cache-size: 10000
misc:
  connect-timeout: %d
  tcp-read-write-timeout: %d
  udp-read-write-timeout: %d
  max-session-count: %d
`, mtu, host, port, user, password, network, netmask, tunConnectTimeout, tunIdleTimeout, tunUDPIdleTimeout, tunMaxSessions), nil
}
