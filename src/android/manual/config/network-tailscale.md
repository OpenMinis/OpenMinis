# 网络：Tailscale、代理、DNS / network, Tailscale, proxies, DNS
keywords: 网络, network, DNS, resolv.conf, Fake-IP, TUN, VPN, minis-config network, 网络路由, routing, 默认路由, default route, defaultRoute, Tailscale, tailnet, exit node, 出口节点, MagicDNS, auth key, tskey, 登录链接, 代理, proxy, proxies, SOCKS5, ALL_PROXY, HTTP_PROXY, Clash, 共存
kind: concept
platform: android
source: src/shared/network/README.md, src/android/app/src/main/java/com/openminis/app/config/fields/NetworkConfigFields.kt, src/android/app/src/main/java/com/openminis/app/config/fields/ContainerDnsFields.kt, src/android/app/src/main/java/com/openminis/app/config/collections/ProxiesCollection.kt
see_also: config/envvars.md

## How it works
- Settings → Network (`minis://settings/network`); `network.routingEnabled` is the master switch (off = everything direct; Tailscale/proxies paused, kept).
- Routes: `network.defaultRoute` = direct | tailscale | proxy:<id or name>; per part `network.routes.<part>` = default | direct | tailscale | proxy:<id>. The parts on this device: `minis-config topic-help network`.
- With a non-direct shell route the shell gets ALL_PROXY / HTTP_PROXY / HTTPS_PROXY / NO_PROXY. How the Tailscale node runs (system VPN or not) is not covered here.

## Log in / status
- `minis-config get network.tailscale.status` → state (off / starting / connecting / needsLogin / connected), loginURL (give it to the user to open), tailnet, IPs, MagicDNS name, devices[].
- Auth key: `minis-config set network.tailscale.authKey '"$$TS_KEY"'` (a `tskey-…` key or `$$ENV`; used once, not stored, cannot be read). Errors: `A Tailscale auth key starts with tskey-`, `Network routing is off; set network.routingEnabled true first`.
- Self-hosted control server (Headscale): `minis-config set network.tailscale.controlURL '"https://headscale.example.com"'` (Settings → Network → Tailscale → Control Server). https only; empty or Tailscale's own host = the official server. A real change signs out and deletes this device's Tailscale identity (destructive), then the node restarts against the new server: log in again with a pre-auth key from it (`headscale preauthkeys create`; any form, the `tskey-` check applies only to Tailscale's server) or the loginURL. Errors: `the control server must use https://`, `not a valid URL (example: https://headscale.example.com)`, `the control server URL must not contain credentials, a query or a fragment`.
- `network.tailscale.loggedIn` = false signs out (cannot be set true). `network.tailscale.signOutAndClear` = true signs out AND deletes the device key (destructive; next login is a new machine) — only when the user asks.
- Other fields: hostname, acceptRoutes (use subnet routes), exitNode (IPv4/name/MagicDNS of a device offering it), exitNodeDNS (default off), exitNodeFailClosed (default off). Full list with descriptions: `minis-config topic-help network`.

## Proxies
Topic `proxies`: name, type socks5|http|https, host, port, username, password (write-only, `$$ENV` ok), bypass. Settings: `minis://settings/proxy`.

## DNS of the shell
`network.dnsMode` auto (default: system DNS, re-read on every network change — needed for proxy apps in Fake-IP / TUN mode and VPN DNS) | custom (`network.dnsCustomServers`, IP literals; empty = auto). Settings: `minis://settings/dns`.

## 常见问法
- 怎么登录 Tailscale / how to log in to Tailscale
- DNS 解析有问题 / DNS problems in the shell
