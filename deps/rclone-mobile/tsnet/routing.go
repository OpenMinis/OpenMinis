package tsnet

import "tailscale.com/net/netns"

// followSystemRouting makes every socket the node opens (control plane,
// DERP, STUN, WireGuard) follow the system routing table, so a system VPN
// the user turned on carries Tailscale's traffic like any other app's.
//
// On Darwin tailscale's netns otherwise pins each socket to the "default"
// physical interface with IP_BOUND_IF (en0 / pdp_ip0; for a utun default
// route it takes the interface the tunnel delegates to). That is right for
// Tailscale's own app, whose node IS the system VPN and must not route its
// own packets back into its tunnel. This node runs in-process with no tunnel
// of its own, so there is no loop to avoid, and pinning skipped the user's
// VPN: with a fake-IP VPN (Surge / Clash / Shadowrocket "fakeip") the system
// resolver answers 198.18.x.x addresses that exist only inside that VPN, so
// a socket pinned to en0 could not reach them, and on networks where only
// the VPN reaches Tailscale's servers nothing connected at all. The login
// page (Safari, through the VPN) then succeeded while the node never saw the
// approval or reached DERP.
//
// Android needs nothing: its netns hook only calls VpnService.protect when a
// protect func is set, and this app never sets one. The switch is read only
// by the Darwin netns code, so it is a no-op elsewhere.
func followSystemRouting() {
	netns.SetDisableBindConnToInterface(backendLogf, true)
}
