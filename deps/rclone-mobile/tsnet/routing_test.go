package tsnet

import (
	"os"
	"strings"
	"testing"
)

// The node must follow the system routing table (a system VPN carries it),
// so Start switches off tailscale's Darwin interface pinning before the
// server starts and opens its first socket.
func TestStartFollowsSystemRoutingBeforeTheNodeStarts(t *testing.T) {
	src, err := os.ReadFile("tsnet.go")
	if err != nil {
		t.Fatal(err)
	}
	s := string(src)
	start := strings.Index(s, "func Start(")
	if start < 0 {
		t.Fatal("Start not found")
	}
	body := s[start:]
	call := strings.Index(body, "followSystemRouting()")
	srvStart := strings.Index(body, "s.Start()")
	if call < 0 || srvStart < 0 || call > srvStart {
		t.Fatalf("followSystemRouting must run before s.Start() (call=%d start=%d)", call, srvStart)
	}

	routing, err := os.ReadFile("routing.go")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(routing), "netns.SetDisableBindConnToInterface(backendLogf, true)") {
		t.Fatal("followSystemRouting must disable binding sockets to an interface")
	}
	// Calling it is harmless and idempotent.
	followSystemRouting()
	followSystemRouting()
}
