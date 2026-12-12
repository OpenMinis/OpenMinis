# 网络<!--@platform ios,macos,android-->：Tailscale、代理、DNS / network, Tailscale, proxies, DNS<!--@end--><!--@platform windows-->：Shell DNS / network, shell DNS<!--@end-->
keywords: 网络, network, DNS, resolv.conf, Fake-IP, TUN, VPN, minis-config network<!--@platform ios,macos,android-->, 网络路由, routing, 默认路由, default route, defaultRoute, Tailscale, tailnet, exit node, 出口节点, MagicDNS, auth key, tskey, 登录链接, 代理, proxy, proxies, SOCKS5, ALL_PROXY, HTTP_PROXY, Clash, 共存<!--@end--><!--@platform ios,macos-->, tsnet, userspace, Surge<!--@end--><!--@platform windows-->, dnsMode, dnsCustomServers, Bonjour, bonjourEnabled<!--@end-->
kind: concept
platform: ios,macos,android,windows
source: src/ios/Agent/Network/NetworkConfigFields.swift, src/ios/Agent/Network/NetworkShellEnvironment.swift, src/ios/Agent/Network/ShellTransparentNet.swift, src/ios/Agent/Network/TailscaleNode.swift, src/ios/Shared/NetworkMonitor.swift, src/shared/network/README.md, src/android/app/src/main/java/com/openminis/app/config/fields/NetworkConfigFields.kt, src/android/app/src/main/java/com/openminis/app/config/fields/ContainerDnsFields.kt, src/android/app/src/main/java/com/openminis/app/config/collections/ProxiesCollection.kt, src/windows/crates/minis-agent/src/offload/config_host.rs
see_also: <!--@platform ios,macos-->config/topics/network.md, <!--@end-->config/envvars.md

<!--@platform ios,macos-->
## How it works
- Settings → Network (`minis://settings/network`); `network.routingEnabled` is the master switch (off = everything direct; Tailscale/proxies paused, kept).
- Routes: `network.defaultRoute` = direct | tailscale | proxy:<id or name>; per part `network.routes.shell|browser|mcp|backup` = default | direct | tailscale | proxy:<id>. shell = curl/git/pip in the shell; browser = in-app browser and browser_use (iOS 17+); mcp = MCP servers; backup = backups and network disks.
- Tailscale is a node inside Minis (tsnet, userspace). No VPN profile: only Minis's own connections reach the tailnet, only while Minis runs. It does not take the system VPN slot.
- The shell reaches the tailnet two ways: tailnet addresses are forwarded transparently on every route (also direct); with a non-direct shell route the app also sets ALL_PROXY / HTTP_PROXY / HTTPS_PROXY / NO_PROXY to its local entry (SOCKS5 + HTTP on 127.0.0.1, random port, per-process password). Inbound connections and ping are not supported.
- Not routable: iCloud/CloudKit, push, the system sign-in sheet. iOS 16: browser and URLSession cannot be routed (shell, MCP, backup can).
<!--@end-->
<!--@platform android-->
## How it works
- Settings → Network (`minis://settings/network`); `network.routingEnabled` is the master switch (off = everything direct; Tailscale/proxies paused, kept).
- Routes: `network.defaultRoute` = direct | tailscale | proxy:<id or name>; per part `network.routes.<part>` = default | direct | tailscale | proxy:<id>. The parts on this device: `minis-config topic-help network`.
- With a non-direct shell route the shell gets ALL_PROXY / HTTP_PROXY / HTTPS_PROXY / NO_PROXY. How the Tailscale node runs (system VPN or not) is not covered here.
<!--@end-->

<!--@platform ios,macos,android-->
## Log in / status
- `minis-config get network.tailscale.status` → state (off / starting / connecting / needsLogin / connected), loginURL (give it to the user to open), tailnet, IPs, MagicDNS name, devices[].
- Auth key: `minis-config set network.tailscale.authKey '"$$TS_KEY"'` (a `tskey-…` key or `$$ENV`; used once, not stored, cannot be read). Errors: `A Tailscale auth key starts with tskey-`, `Network routing is off; set network.routingEnabled true first`.
<!--@end-->
<!--@platform android-->
- Self-hosted control server (Headscale): `minis-config set network.tailscale.controlURL '"https://headscale.example.com"'` (Settings → Network → Tailscale → Control Server). https only; empty or Tailscale's own host = the official server. A real change signs out and deletes this device's Tailscale identity (destructive), then the node restarts against the new server: log in again with a pre-auth key from it (`headscale preauthkeys create`; any form, the `tskey-` check applies only to Tailscale's server) or the loginURL. Errors: `the control server must use https://`, `not a valid URL (example: https://headscale.example.com)`, `the control server URL must not contain credentials, a query or a fragment`.
<!--@end-->
<!--@platform ios,macos,android-->
- `network.tailscale.loggedIn` = false signs out (cannot be set true). `network.tailscale.signOutAndClear` = true signs out AND deletes the device key (destructive; next login is a new machine) — only when the user asks.
- Other fields: hostname, acceptRoutes (use subnet routes), exitNode (IPv4/name/MagicDNS of a device offering it), exitNodeDNS (default off), exitNodeFailClosed (default off). Full list with descriptions: <!--@platform ios,macos-->config/topics/network.md or <!--@end-->`minis-config topic-help network`.

## Proxies
Topic `proxies`: name, type socks5|http|https, host, port, username, password (write-only, `$$ENV` ok), bypass. Settings: `minis://settings/proxy`.
<!--@end-->

## DNS of the shell
`network.dnsMode` auto (default: system DNS, re-read on every network change — needed for proxy apps in Fake-IP / TUN mode and VPN DNS) | custom (`network.dnsCustomServers`, IP literals<!--@platform ios,macos-->, first 3 used<!--@end-->; empty = auto). <!--@platform ios,macos,android-->Settings: `minis://settings/dns`.<!--@end--><!--@platform windows-->`network.bonjourEnabled` switches Bonjour (minis-bonjour) on or off. There is no Network settings page: change these with minis-config.<!--@end-->

<!--@platform ios,macos-->
## Surge / other VPN or proxy apps (what the source supports)
- Minis's Tailscale does not use the system VPN, so it does not compete for the VPN slot.
- Defaults were chosen for VPN/TUN apps: dnsMode auto, exitNodeDNS off ("DNS that only works on this device (a VPN app's, a company's) keeps working").
- Anything else (rule order in Surge, MagicDNS through Surge, "turn the proxy off first"): no source evidence — test, don't assert.
<!--@end-->

## 常见问法
<!--@platform ios,macos-->
- Tailscale 必须关代理吗 / must I turn off my proxy for Tailscale
- 开了 Surge 后 Tailscale 连不上 / Tailscale fails with Surge on
- shell 怎么访问 tailnet 里的机器 / reach a tailnet machine from the shell
<!--@end-->
<!--@platform ios,macos,android-->
- 怎么登录 Tailscale / how to log in to Tailscale
<!--@end-->
- DNS 解析有问题 / DNS problems in the shell
