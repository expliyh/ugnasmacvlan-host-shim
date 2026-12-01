# macvlan-host-shim

让 **NAS 宿主机与 macvlan 容器双向互通** 的小工具（Docker 容器）。

> 用一个 `shim` 接口 + 宿主 IP 复制 + 按容器维护 `/32` 路由，
> 解决 macvlan 「宿主 ↔ 容器」互不可见的老问题。
>
> 特别针对 **绿联 NAS（UGOS）的策略路由** 做了兼容：容器访问 NAS 主 IP 时，
> 回包会被 `from <宿主IP> lookup <table>` 规则拉回父接口，本工具会把
> 容器路由同步写进对应的策略表（自动识别，名字或数字表号都支持）。

---

## 问题是什么

Docker 的 macvlan 网络让容器直接拿 LAN IP，看起来像独立设备，但有个内核层面的限制：

```
macvlan 子接口  ←/→  父接口（宿主自己的 IP）   互相不可见
```

表现就是：

| 方向 | 默认结果 |
|---|---|
| 容器 → 宿主主 IP（如 `192.168.1.10`） | ❌ ARP 不通，`INCOMPLETE` |
| 宿主 → 容器 | ❌ 不通 |
| 容器 → 网关 / 其他 LAN 设备 | ✅ 正常 |

## 解决思路

1. 在父接口上再建一个 macvlan 接口（`shim`），它是容器的**兄弟**接口，可以和容器互访；
2. 把宿主的主 IP **也复制到 shim 上**，这样容器 ARP 宿主时拿到的是 shim 的 MAC；
3. 给每个 macvlan 容器加 `/32` 路由指向 shim（`ip route add <container>/32 dev shim`）；
4. 如果系统存在**策略路由表**（例如绿联 NAS 的 `from <宿主IP> lookup table_bridge0`），
   这些 `/32` 也要写进对应表，否则源地址为宿主 IP 的回包会被拉回父接口。

这类做法本质上是在 macvlan 的父子隔离之上，给容器和宿主补一条 L2 可达的旁路。

## 用法

```bash
# 1. 准备一个 macvlan 网络（如果还没有）
docker network create -d macvlan \
  --subnet 192.168.1.0/24 --gateway 192.168.1.1 \
  -o parent=eth0 macvlan

# 2. 启动本工具
cp docker-compose.example.yml docker-compose.yml
# 按需修改 PARENT / NETWORK
docker compose up -d --build
```

容器起来后，任何接入该 macvlan 网络的容器都会自动获得双向路由，**业务容器不需要任何改动**。

### 环境变量

| 变量 | 默认值 | 说明 |
|---|---|---|
| `PARENT` | — | **必填**，macvlan 父接口（`br0` / `bridge0` / `eth0`…） |
| `NETWORK` | `macvlan` | 要纳管的 docker macvlan 网络名 |
| `SHIM` | `mac-host-shim` | 宿主机侧 shim 接口名 |
| `HOST_CIDR` | 自动探测 | 要复制到 shim 的宿主地址，如 `192.168.1.10/24` |
| `SHIM_IP` | 空 | 可选，给 shim 额外加一个独立地址 |
| `SUBNET` / `GATEWAY` | 空 | 仅当网络不存在、需要自动创建时使用 |
| `RESYNC_INTERVAL` | `30` | 兜底全量同步间隔（秒） |
| `DNS_DOMAIN` | 空 | 开启 `<容器名>.$DNS_DOMAIN` 解析，留空关闭 |
| `DNS_LISTEN` | 取 `SHIM_IP` | DNS 监听地址 |
| `DNS_UPSTREAM` | 默认路由网关 | 其他域名转发给谁 |

## 可选：自动 DNS

设置 `DNS_DOMAIN`（如 `docker.example.com`）后，容器会内置一个 dnsmasq：

- 监听 `DNS_LISTEN`（默认就是 shim 的地址，例如 `192.168.1.250:53`）
- 按 Docker API 自动生成 `容器名.DNS_DOMAIN → 容器 IP` 的记录
- 容器启停时自动增删，无需手工维护
- 其他域名原样转发给 `DNS_UPSTREAM`

例如：

```bash
nslookup homebox.docker.example.com 192.168.1.250
# Address: 192.168.1.20
```

只对这个子域做权威解析，未知名返回 NXDOMAIN，不会污染上游。

要让局域网设备都能用，需要在你的主 DNS（路由器 / AdGuard Home 等）上加一条**条件转发**：
`*.docker.example.com` → `192.168.1.250`。

## 验证

```bash
# 路由是否加上
ip route show dev mac-host-shim
ip route show table <策略表ID> dev mac-host-shim

# 双向连通
ping <容器IP>                        # 宿主 -> 容器
docker exec <容器> ping <宿主主IP>   # 容器 -> 宿主
```

## 已知限制

- **bridge 网络容器仍然访问不到 macvlan 容器**（反方向同理），需要让它们同网络，或给容器双网络；
- macvlan 容器之间、容器到 LAN 其他设备不受影响；
- 宿主 IP 同时存在于父接口和 shim 上，极少数设备可能出现 ARP 缓存抖动；
- 需要 `docker.sock`，等于 root 权限，请只在可信环境使用；
- 仅支持 Linux 宿主机（macvlan + netlink）。

## 适用环境

- 绿联 NAS（UGOS，含策略路由 `table_bridge0`）— 已实测
- 群晖 / 普通 Linux（`ovs_eth0` / `eth0`）— 未实测，理论上通用

## License

AGPLv3
