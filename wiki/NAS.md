# NAS (Synology, QNAP and others)

The image runs on NAS units, including those with old vendor kernels such as Synology DSM on 4.4 or 5.10.

## What you set

NAS kernels (Synology DSM on 4.4 and on 5.10 alike) are built without nftables and without WireGuard. The image then runs on `wireguard-go` and programs the firewall with iptables-legacy and ipset; it chooses this by itself and says so in the log (`Firewall backend: iptables-legacy with ipset`). A container cannot load kernel modules, so load them on the host once per boot (a boot-up task run as root):

```bash
for m in tun ip6_tables ip6table_filter ip6table_mangle ip_set ip_set_hash_net xt_set; do /sbin/modprobe "$m"; done
```

and give the container the tun device (`devices: [/dev/net/tun]`). If the device node is missing, create it in the same task: `mkdir -p /dev/net; [ -c /dev/net/tun ] || mknod /dev/net/tun c 10 200; chmod 600 /dev/net/tun`.

## What the image handles by itself

What such a kernel cannot do, and what the image does instead:

| Missing in the kernel | Effect |
|---|---|
| TTL / hop-limit target | `TTL_SET` is skipped with a warning; forwarded traffic keeps its own TTL |
| IPv6 NAT table | IPv6 cannot be masqueraded: `IPV6_NAT`, `GATEWAY_NAT6` and IPv6 next-hop gateways are not available. One warning is logged, and IPv6 that would have needed NAT is dropped, never sent out un-NATed. IPv6 through a WireGuard upstream that routes the addresses itself (`GATEWAY_NAT6=false`) still works |
| ip6tables not loaded at all | IPv6 is switched off for the whole container, with a warning |
| REJECT target | a blocked peer is refused by a `prohibit` routing rule instead — the device still gets an ICMP error at once |
| next-hop match | the kill switch guards next-hop gateways by interface; see [Gateway Mode](Gateway-Mode#on-the-iptables-backend) |

## Docker Compose

For Synology **Container Manager** (Project → Create, paste the file) or `docker compose` over SSH, after the boot-up task above:

```yaml
services:
  wireguard:
    image: azinchen/wireguard:latest
    container_name: wireguard
    restart: unless-stopped
    cap_add: [NET_ADMIN]
    devices: [/dev/net/tun]
    sysctls: [net.ipv4.ip_forward=1]
    ports: ["51820:51820/udp"]
    environment:
      - SERVER_ENDPOINT=vpn.example.com     # DNS name or IP your devices dial (port 51820 implied)
      - PEERS=alice,bob
    volumes:
      - ./volumes/config:/etc/wireguard
```

Forward UDP port `51820` on your router to the NAS. The rest is as in [[Getting Started]].

## Tested

Every change to the image is tested on a Docker host with a NAS-like 4.4 kernel: no nftables, no WireGuard module, and without the netfilter modules a NAS vendor kernel lacks (TTL target, IPv6 NAT, REJECT). The tests cover peers, gateway mode and the kill switch, `wireguard-go`, and IPv6.

## Troubleshooting

`no usable firewall: the host kernel has neither nftables nor iptables with ipset` in the log means the modules above are not loaded. See [[Troubleshooting]].
