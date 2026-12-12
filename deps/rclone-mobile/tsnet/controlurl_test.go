package tsnet

import (
	"os"
	"strings"
	"testing"
)

func TestNormalizeControlURL(t *testing.T) {
	ok := map[string]string{
		"":                                   "",
		"   ":                                "",
		"https://headscale.example.com":      "https://headscale.example.com",
		" https://Headscale.Example.com/ ":   "https://headscale.example.com",
		"HTTPS://hs.example.com:8443":        "https://hs.example.com:8443",
		"https://example.com/headscale/":     "https://example.com/headscale",
		"https://controlplane.tailscale.com": "",
		"https://login.tailscale.com/":       "",
		"https://LOGIN.tailscale.com":        "",
	}
	for in, want := range ok {
		got, err := NormalizeControlURL(in)
		if err != nil || got != want {
			t.Errorf("NormalizeControlURL(%q) = %q, %v; want %q", in, got, err, want)
		}
	}
	bad := []string{
		"http://headscale.example.com",
		"headscale.example.com",
		"ftp://x.example.com",
		"https://",
		"https://user:pw@hs.example.com",
		"https://hs.example.com/?a=1",
		"https://hs.example.com/#x",
		"not a url",
	}
	for _, in := range bad {
		if got, err := NormalizeControlURL(in); err == nil {
			t.Errorf("NormalizeControlURL(%q) = %q, want an error", in, got)
		}
	}
}

func TestSetControlURLKeepsThePreviousValueOnError(t *testing.T) {
	t.Cleanup(func() { _ = SetControlURL("") })
	if err := SetControlURL("https://hs.example.com"); err != nil {
		t.Fatal(err)
	}
	if err := SetControlURL("http://insecure.example.com"); err == nil {
		t.Fatal("http must be refused")
	}
	if got := currentControlURL(); got != "https://hs.example.com" {
		t.Fatalf("a refused value replaced the previous one: %q", got)
	}
	if err := SetControlURL(""); err != nil || currentControlURL() != "" {
		t.Fatalf("empty must restore the official server, got %q %v", currentControlURL(), err)
	}
}

// Empty keeps today's behaviour: Start passes the value straight through as
// ts.Server.ControlURL, and tsnet copies it into prefs.ControlURL, where ""
// means Tailscale's own server.
func TestStartPassesTheControlURLToTheServer(t *testing.T) {
	src, err := os.ReadFile("tsnet.go")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(src), "ControlURL: currentControlURL(),") {
		t.Fatal("Start must set ts.Server.ControlURL from currentControlURL()")
	}
	if currentControlURL() != "" {
		t.Fatal("the default must be the official server (empty)")
	}
}
