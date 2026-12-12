package tsnet

import (
	"errors"
	"net/url"
	"strings"
	"sync"
)

// [FEAT-261108-01] OpenMinis/OpenMinis#508: an optional coordination server
// (a self-hosted Headscale / private login server) instead of Tailscale's.
// Empty, the default, keeps the official server: tsnet then leaves
// prefs.ControlURL empty exactly as before this setting existed.
//
// It is read by Start, so it applies to the next start. Switching servers
// changes the node's identity: the app signs out and clears the state
// directory before it starts the node with a new value.

var (
	controlMu  sync.Mutex
	controlURL string
)

// officialControlHosts are the hosts that mean "Tailscale's own server";
// they normalize to empty so picking them never resets the node.
var officialControlHosts = map[string]bool{
	"controlplane.tailscale.com": true,
	"login.tailscale.com":        true,
}

// NormalizeControlURL validates a coordination server URL and returns the
// form Start uses: "" for the official server, else an https URL without a
// trailing slash. Only https is accepted: the control plane hands out node
// keys and the login page.
func NormalizeControlURL(raw string) (string, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return "", nil
	}
	u, err := url.Parse(s)
	if err != nil || u.Host == "" {
		return "", errors.New("not a valid URL (example: https://headscale.example.com)")
	}
	if !strings.EqualFold(u.Scheme, "https") {
		return "", errors.New("the control server must use https://")
	}
	if u.User != nil || u.RawQuery != "" || u.Fragment != "" {
		return "", errors.New("the control server URL must not contain credentials, a query or a fragment")
	}
	if officialControlHosts[strings.ToLower(u.Hostname())] && (u.Path == "" || u.Path == "/") {
		return "", nil
	}
	u.Scheme = "https"
	u.Host = strings.ToLower(u.Host)
	return strings.TrimRight(u.String(), "/"), nil
}

// SetControlURL sets the coordination server for the next Start ("" =
// official). The value is normalized; an invalid one is refused and the
// previous value kept.
func SetControlURL(raw string) error {
	v, err := NormalizeControlURL(raw)
	if err != nil {
		return err
	}
	controlMu.Lock()
	controlURL = v
	controlMu.Unlock()
	return nil
}

func currentControlURL() string {
	controlMu.Lock()
	defer controlMu.Unlock()
	return controlURL
}
