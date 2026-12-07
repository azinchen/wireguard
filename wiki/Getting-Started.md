# Getting Started

## 1. Requirements

- Docker with `--cap-add=NET_ADMIN` and `--sysctl net.ipv4.ip_forward=1` for the container.
- A host kernel with WireGuard (Linux 5.6+, or the `wireguard` dkms module; load it once with `modprobe wireguard` if it is not auto-loaded). Without it, add `--device /dev/net/tun` and the image falls back to `wireguard-go` automatically.
- UDP port `51820` reachable from your devices (port-forward it on your router / cloud firewall).
- A host kernel with nftables, or with iptables and ipset — see the next section for a NAS.

### On a NAS (Synology and similar)

NAS kernels (Synology DSM on 4.4 and on 5.10 alike) are built without nftables and without WireGuard. The image then runs on `wireguard-go` and programs the firewall with iptables-legacy and ipset; it chooses this by itself and says so in the log (`Firewall backend: iptables-legacy with ipset`). A container cannot load kernel modules, so load them on the host once per boot (a boot-up task run as root):

```bash
for m in tun ip6_tables ip6table_filter ip6table_mangle ip_set ip_set_hash_net xt_set; do /sbin/modprobe "$m"; done
```

and give the container the tun device (`devices: [/dev/net/tun]`). If the device node is missing, create it in the same task: `mkdir -p /dev/net; [ -c /dev/net/tun ] || mknod /dev/net/tun c 10 200; chmod 600 /dev/net/tun`.

What such a kernel cannot do, and what the image does instead:

| Missing in the kernel | Effect |
|---|---|
| TTL / hop-limit target | `TTL_SET` is skipped with a warning; forwarded traffic keeps its own TTL |
| IPv6 NAT table | IPv6 cannot be masqueraded: `IPV6_NAT`, `GATEWAY_NAT6` and IPv6 next-hop gateways are not available. One warning is logged, and IPv6 that would have needed NAT is dropped, never sent out un-NATed. IPv6 through a WireGuard upstream that routes the addresses itself (`GATEWAY_NAT6=false`) still works |
| ip6tables not loaded at all | IPv6 is switched off for the whole container, with a warning |
| REJECT target | a blocked peer is refused by a `prohibit` routing rule instead — the device still gets an ICMP error at once |
| next-hop match | the kill switch guards next-hop gateways by interface; see [Gateway Mode](Gateway-Mode#on-the-iptables-backend) |

## 2. Compose file

```yaml
services:
  wireguard:
    image: azinchen/wireguard:latest
    container_name: wireguard
    restart: unless-stopped
    cap_add: [NET_ADMIN]
    sysctls: [net.ipv4.ip_forward=1]
    ports: ["51820:51820/udp"]
    environment:
      - SERVER_ENDPOINT=vpn.example.com     # DNS name or IP your devices dial (port 51820 implied)
      - PEERS=alice,bob
    volumes:
      - ./volumes/config:/etc/wireguard
```

```bash
docker compose up -d
docker compose logs wireguard
```

The first start generates the server keypair, one keypair + pre-shared key per peer, assigns `10.10.10.2` and `10.10.10.3`, and writes `alice.conf` / `bob.conf` (plus QR PNGs) under `volumes/config/peers/<name>/`. Everything is persisted: restarts, upgrades and added peers never change an existing peer's key or address.

## 3. Connect a device

```bash
docker exec wireguard peer-conf alice --qr      # scan in the WireGuard app
docker exec wireguard peer-conf bob > bob.conf  # import on a laptop / router
```

`SERVER_ENDPOINT` is what ends up in `Endpoint =`. If you leave it unset the configs carry `<SERVER_ENDPOINT>:51820` and the log warns once; fill it in by hand or set the variable.

## 4. Check

```bash
docker exec wireguard peer-report          # state, last handshake, traffic per peer
docker exec wireguard network-diagnostic   # routing, kill switch, exit IP per gateway
```

## 5. Next

- Prefer a file over the `PEERS` variable, with per-peer options (exit, networks behind the peer, DNS, split tunnel): **[[Peers]]**.
- Send peers out through other VPNs or other peers: **[[Gateway Mode]]** and **[[Exit Nodes and Upstreams]]**.
- Use the container as a tunnel for other containers: **[[Sidecar Mode]]**.
