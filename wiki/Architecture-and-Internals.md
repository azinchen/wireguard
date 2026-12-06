# Architecture and Internals

## Stack

| Layer | What |
|---|---|
| Base | Alpine Linux, pinned apk versions |
| Init / supervisor | s6-overlay |
| VPN | WireGuard: the kernel module through `wg` (`wireguard-tools-wg`), `wireguard-go` as fallback |
| Firewall / routing | nftables (iptables-legacy + ipset on kernels without it), iproute2 policy routing. No wg-quick. |

## Multi-stage build

1. **`s6-fetch`** — downloads the architecture-appropriate s6-overlay tarballs.
2. **`rootfs`** — assembles `root/` (services, scripts) + s6; normalizes permissions; stamps the image version into `backend-functions`.
3. **Final** — Alpine + runtime packages, one `COPY` of the rootfs, `ENTRYPOINT ["/init"]`, `S6_BEHAVIOUR_IF_STAGE2_FAILS=2` so a failed init oneshot aborts the container (fail-closed).

## Startup: the s6 service graph

```
init-env ─► init-nat ─► init-upstreams ─► init-vpngw ─► svc-wireguard (longrun)
                                                         svc-peer-watch · svc-vpngw-watch · svc-vpngw-gw-resolve (idle unless enabled)
```

| Service | Does |
|---|---|
| **init-env** | validates every variable; IPv6 availability; generates the server keypair; parses `PEERS` + `peers.conf` into normalized records (`/run/wireguard/peers.def`), generating keys and allocating/persisting addresses and exit-node ports; writes device configs + QR; in sidecar mode saves Docker's `resolv.conf` and rewrites it to `DNS`. |
| **init-nat** | forwarding sysctls; `table inet wg`: forward chain (policy drop; `wg0 → WAN`, `wg0 → wg-*`, `wg0 → gateway egress interfaces`, return traffic, `wg0 → wg0`, sidecar clients) and masquerade (`VPN_SUBNET` on the WAN and gateway interfaces, `IPV6_SUBNET` on gateway interfaces and with `IPV6_NAT=1` on the WAN, everything entering a `wg-*` tunnel); `inet wg_mss` (MSS clamp); chain `ttl` in `inet wg` (`TTL_SET`). |
| **init-upstreams** | brings up `wg-<name>` for every exit node (config generated from the record) and every `UPSTREAMS_DIR/*.conf` (sanitised); resolves `Endpoint` hostnames; records each interface's families in `/run/wireguard/ifaces/`. |
| **init-vpngw** | named gateways → routing tables (`default via <ip>` or `default dev wg-<name>`); peer map; subnet default; `LOCAL_GATEWAY` rule; kill switch `inet wg_gw`; per-peer policy rules and set membership. State in `/run/wireguard/vpngw/`. |
| **svc-wireguard** | creates `wg0` (`ip link add` + `wg setconf`), adds the server address and `allowed=` routes, then blocks; `SIGHUP` → `wg-reload`; `finish` removes `wg0`. |
| **watchers** | `inotifyd` on the peers file / map file (`PEERS_WATCH`, `VPN_PEER_GATEWAY_WATCH`); the resolver loop: scheduled re-resolution of gateways and endpoints (`VPN_GATEWAYS_RESOLVE_INTERVAL`), or, without it, the always-on endpoint watch that re-resolves a dial-out endpoint once its handshake is older than `UPSTREAM_HANDSHAKE_TIMEOUT`. |

## Why no wg-quick

wg-quick owns the default route (its fwmark + `suppress_prefixlength` trick), edits `resolv.conf`, runs hooks from the conf and needs bash. A node with several tunnels and policy routing needs none of that and must not have a provider conf take over its default route. The image uses `ip` + `wg setconf` to create interfaces and `wg syncconf` to reload peers without touching unchanged ones; the single piece of wg-quick behaviour it keeps — fwmarking WireGuard's own sockets so they are never routed into a tunnel — is explicit (`WG_FWMARK`).

## Routing model

Source policy routing keyed on peer addresses (static, so installed at boot and reconciled on reload — no connect hook as in ocserv-server):

- rule prio `800`: `to <cidr> lookup main` for `VPN_SUBNET`, `IPV6_SUBNET` (when routed) and every `allowed=` network — peer-to-peer traffic never enters a gateway table
- rule prio `900`: one `from <cidr> lookup <table>` per address of a mapped peer (its `/32` and every `allowed=` network); `direct` → `main`
- rule prio `1000`: `from VPN_SUBNET lookup 100` for the subnet default (or `lookup main` in sidecar mode)
- rule prio `700`: `fwmark 0xca6c lookup main` — WireGuard's own encrypted UDP always uses the main table, ahead of every source rule (`WG_MARK_RULE_PRIO`)
- rule prio `1100`: `iif lo lookup <table>` for `LOCAL_GATEWAY`
- tables `101, 102, …`: one per named gateway, `default via <next-hop>` or `default dev wg-<name>`, each closed by `unreachable default metric 4294967295` so a table that lost its route never falls through to `main`

Kill switch `inet wg_gw` (forward hook, priority −10): per-gateway guards (next-hop guard or interface guard), `direct`/`block` sets, the subnet default guard; in sidecar mode also `output`/`input` chains with policy drop. A `postrouting` NAT chain masquerades `IPV6_SUBNET` sources heading to an IP next-hop gateway on `WAN_IF` (selected by the same per-gateway sets, so `direct` peers stay under `IPV6_NAT`).

## Firewall backends

`init-env` picks the backend once per start (`FIREWALL_BACKEND`, default `auto`) and writes it to `/run/wireguard/fw_backend`: nftables if a table can be created, otherwise iptables-legacy if the `filter`, `nat` and `mangle` tables and ipset work, otherwise the container stops. Every script goes through the same helpers in `backend-functions`, so both backends carry the same rules:

| | nftables | iptables-legacy |
|---|---|---|
| forward / NAT | `table inet wg` | chains `WG_FWD` (filter), `WG_NAT` (nat) |
| kill switch | `table inet wg_gw` | chains `WG_GW`, `WG_GW_SUB`; sidecar: `WG_OUT`, `WG_IN` |
| MSS clamp, `TTL_SET` | `table inet wg_mss` | chains `WG_MSS_PRE`, `WG_MSS_POST`, `WG_TTL` (mangle) |
| address sets | named sets (`gw_nl_v4`, `direct_v4`, `v4_block`, …) | ipset `hash:net` sets with the same names prefixed `wg.` |
| blocked peer | `reject with icmp admin-prohibited` | drop, plus `ip rule … prohibit` (priority `VPN_LOCAL_RULE_PRIO` − 20) for the ICMP error |
| next-hop gateway guard | `rt nexthop` | outgoing interface, backed by the fallback route and the routing self-check ([Gateway Mode](Gateway-Mode#on-the-iptables-backend)) |

The iptables rules are loaded per table with `iptables-legacy-restore --noflush`, which replaces the image's own chains atomically and leaves every other rule in the namespace alone. Kernel features the iptables backend may find missing (TTL target, IPv6 NAT, ip6tables) are probed at start and degrade with a warning, never silently: see [Getting Started](Getting-Started#on-a-nas-synology-and-similar).

## Filesystem map

| Path | Role |
|---|---|
| `/etc/wireguard/` (volume) | `server/` keys, `peers.conf`, `peers/<name>/` (keys, address, device config, QR), `upstreams/`, optional map files |
| `/run/wireguard/` | generated interface configs (`wg0.conf`, `wg-<name>.conf`), `peers.def` / `peers.applied` (normalized records), `ifaces/` (tunnel capabilities, endpoints), `vpngw/` (gateways, subnet, local, applied rules) |
| `/usr/local/bin/` | `backend-functions` (shared env + helpers), `wg-reload`, `peer-conf`, `peer-report`, `network-diagnostic`, `healthcheck`, `vpngw-gw-resolve` |

## Shared contract with the sibling images

`VPN_GATEWAY*`, `VPN_GATEWAYS*`, `MSS`, `TTL_SET`, `IPV6_*`, `HEALTH_CHECK_*`, `FORWARD_FROM*`, `NETWORK*`, `DNS` keep the semantics they have in ocserv-server, openconnect-client and nordvpn-wg; `VPN_USER_*` becomes `VPN_PEER_*`. `TTL_INC` and `GATEWAY_DNS` are reserved and refused.
