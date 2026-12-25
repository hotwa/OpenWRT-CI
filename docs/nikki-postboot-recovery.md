# Nikki 启动后恢复

2026-10 的 CS02 现场日志还定位到每日 04:10 的直接故障链：订阅同步由 cron
启动，Nikki 的 stop/start 阶段再调用 `/etc/init.d/cron restart`，procd
终止 cron cgroup 时连同尚未执行完的 Nikki restart 一并杀死。包级
`patch_nikki_cron_self_restart.py` 在构建时去掉这两处显式 cron 重启，保留
对 `/etc/crontabs/root` 的编辑；OpenWrt cron 的 procd 实例已经用
`procd_set_param file` 监视该文件。上游 init 结构变化时构建会失败，待人工复核。

`nikki-boot-guard` 在正常开机流程后延迟 120 秒执行一次。仅当 Nikki 配置已
启用、WAN 默认路由已出现而 mihomo 核心仍未运行时，才在与订阅同步共用的锁下
限时重试一次 `/etc/init.d/nikki start`。它不会改变订阅、代理规则或启用状态。

每日 04:10 的订阅同步在完成后也核验已启用的核心；若核心缺失，仅重试一次并
记录失败，避免“订阅同步成功”掩盖核心未运行。排查时查看
`logread -e nikki-boot-guard`、`/var/log/nikki-subscription-sync.log` 和
`/var/log/nikki/app.log`。若 Nikki 配置允许停机清日志，应在手动重启服务前
先保存日志，否则不能从重启后的日志倒推原始停止原因。

## 升级后开机 LAN 透明代理失效（晚起 LAN 劫持刷新）

### 现象

- RE-CS-02（`192.168.11.1`）固件升级后，mihomo 进程、TUN 设备、`table inet nikki` 均存在，路由器本机代理正常。
- LAN 客户端无法走透明代理：DNS 返回污染地址（如 `2001::1`、`31.13.92.37`），TLS 被 reset。
- `nft list set inet nikki lan_inbound_device` 存在但 `elements` 为空；`lan_dns_hijack` / `lan_redirect` / `lan_tun` 计数器始终为 0。

### 根因

1. Nikki 在 boot 阶段由 `/etc/init.d/nikki` 调用 `utpl -S /etc/nikki/ucode/hijack.ut` 渲染 nft 规则。
2. `hijack.ut` 通过 `ubus.call('network.interface', 'status', {'interface': interface})` 读取
   `nikki.proxy.lan_inbound_interface`（默认 `lan`）的 `l3_device`，写入 `set lan_inbound_device`。
3. OpenWrt 的 network 服务是异步初始化接口的：`S20network` 返回时 `br-lan` 可能还没有在 ubus
   `network.interface.lan` 中注册 `l3_device`。升级后启动时序变慢（实测 `br-lan` 在 boot 约 3 分钟后
   才 ifup，而 `S99nikki` 早已跑完 `service_started`），渲染出 `elements = { }` 的空集合。
4. `lan_dns_hijack` / `lan_redirect` / `lan_tun` 用 `iifname @lan_inbound_device` 匹配，集合为空 →
   LAN 报文完全不进 Nikki 链。
5. 既有的 `/etc/hotplug.d/iface/98-nikki-controller-lan` 只在启动超时后做 controller API 重绑（HUP），
   不会重建 nft 表，因此失效状态会一直保持到手动重启 Nikki。

仅调整 `rc.d` 启动顺序（如把 Nikki 挪到 nftables 之后）不够：network 是异步的，任何固定顺序或
固定 `sleep` 都无法保证 `l3_device` 已就绪。

### 修复

新增固件 overlay 热插拔脚本 `files/etc/hotplug.d/iface/99-nikki-hijack-refresh`（构建时 stage 到
`/etc/hotplug.d/iface/99-nikki-hijack-refresh`，权限 100755）：

- 仅在 `ACTION=ifup` 且 `INTERFACE` 属于 `uci get nikki.proxy.lan_inbound_interface` 时动作。
- 要求 Nikki 正在运行（`/var/run/nikki/nikki.pid` 对应 `/proc/<pid>` 存在）且 `table inet nikki` 存在。
- 通过 `ubus call network.interface.<iface> status` 等待并读取 `l3_device`（回退 `device`，最多重试
  `NIKKI_LAN_DEVICE_WAIT_SECONDS`，默认 10 秒）。
- `nft list set inet nikki lan_inbound_device` 已包含该设备 → 直接退出（正常开机路径 / 已刷新过）。
- 未包含 → `utpl -S /etc/nikki/ucode/hijack.ut` 重新渲染，校验输出含 `table inet nikki {` 和
  `"<device>"`，再以 `destroy table inet nikki` + 新表 的原子事务 `nft -f -` 替换；成功后
  `logger -t nikki "refreshed hijack table after <iface> became ready (<device>)"`。
- 不重启 mihomo、不改 UCI / 订阅、不改代理规则与端口；设备名通过 UCI + ubus 动态解析，支持多 LAN 接口。

`.github/workflows/WRT-CORE.yml` 的 feature overlay staging 段同步 `cp -f` + `chmod 0755` 该文件。

### 为什么不在 init 里加固定等待

`nikki_wait_controller_lan`（启动阶段等待 controller LAN IP，默认 45 秒）已是既有机制，其超时会写
`/var/run/nikki/controller-lan-pending` 交给 `98-nikki-controller-lan` 处理。慢启动时 `br-lan`
晚到约 3 分钟，把 init 的等待拉长到分钟级会阻塞 `rcS` 后续脚本，且仍有竞态；因此以 ifup 热插拔
刷新作为主兜底（lan 一就绪立即刷新，无需固定等待）。

### 测试

`tests/test_nikki_hijack_refresh.sh`：mock `uci` / `ubus` / `jsonfilter` / `utpl` / `nft` /
`logger` / pid 文件，覆盖：缺设备 → 刷新；已包含 → 不动作；非配置接口 / ifdown → 不动作；
Nikki 未运行或表不存在 → 不动作；`utpl` 失败 → 不替换；渲染结果不含目标设备 / 不含
`table inet nikki {` → 不替换；`nft -f -` 失败 → 不记成功日志；多 LAN 接口；`l3_device` 为空
时回退 `device`；ubus 无设备 → 不动作。同时校验脚本可执行位与 WRT-CORE 的 staging 行。

### 刷机后验证

```sh
# 1. 集合包含 LAN 设备
nft list set inet nikki lan_inbound_device        # 期望 elements = { "br-lan" }
# 2. LAN 劫持链计数随流量增长
nft list chain inet nikki lan_redirect
nft list chain inet nikki lan_dns_hijack
# 3. 日志
logread | grep -i nikki | tail
# 期望（正常顺序时无需刷新；晚起时可见）:
#   nikki: refreshed hijack table after lan became ready (br-lan)

# 4. LAN 客户端
curl -s -o /dev/null -w '%{http_code}\n' https://www.google.com/generate_204   # 期望 204
```

注意：无需重启 Nikki、无需手动 reload，开机后 LAN 透明代理应直接可用。现场手工部署的
`/etc/hotplug.d/iface/99-nikki-hijack-refresh` 行为与此文件一致，后续新固件自带该修复。
