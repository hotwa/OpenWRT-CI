# CPE-5G 电信官方流量软校准方案（`cs02-11` 容器 + `cpe-5g-s13` 轻量脚本）

为避免在仅约 `800 MiB` RAM 的 `cpe-5g-s13` 上常驻 Python/Docker 查询服务，并防止运营商接口风控/滑块导致误断网，采用 **「`cs02-11` Tailnet 内网采集 + `cpe-5g-s13` 无常驻内存软校准 + 本地 `vnstat` 兜底」** 架构。

## 1. 在 `cs02-11`（3GB RAM / 224G `/data`）部署采集容器

1. 在 `cs02-11` 本地创建并填写 `/data/telecom-monitor/config/` 凭据文件（权限 `0700`/`0600`，**绝不提交进 Git 或固件镜像**），格式见上游 [`Cp0204/ChinaTelecomMonitor`](https://github.com/Cp0204/ChinaTelecomMonitor)。
2. 运行部署脚本（强制仅绑定 `cs02-11` 的 `tailscale0` `100.64.x.x:10000`，拒绝 `0.0.0.0`）：
   ```sh
   sh /path/to/Scripts/office-re-cs-02/deploy-telecom-monitor.sh
   ```

## 2. 在 `cpe-5g-s13` 启用轻量软校准脚本

固件已内置 `/usr/libexec/cpe5g-ipv6/telecom-quota-calibrate.sh`（纯 POSIX `sh`，默认关闭）。在 `/data/cpe5g-quota/telecom-calibrate.json`（权限 `0600`）写入配置后即可启用：

```json
{
  "enabled": true,
  "endpoint": "http://cs02-11.hs.jmsu.top:10000/summary",
  "limit_gib": 40
}
```

> 若接口需要传参，请将鉴权参数放在 `cs02-11` 容器配置中（推荐），或仅填写 Tailnet/RFC1918 内网地址；脚本会拒绝任何公网 URL。

添加到 `cpe-5g-s13` `crontab -e`（每 30 分钟执行一次，跑完即退）：

```cron
*/30 * * * * /usr/libexec/cpe5g-ipv6/telecom-quota-calibrate.sh >/dev/null 2>&1 #cpe5g-telecom-calibrate
```

## 3. 安全边界（Fail-Soft）

- 状态输出至 `/var/run/cpe5g-ipv6/telecom-calibration.json`（`ok`、`used_mib`、`total_mib`、`ratio_pct`、`alert_level`: `ok`/`warn_80`/`crit_90`/`over_100`）；
- 超时、HTTP 报错、滑块验证码或字段变化时，**保留上次有效结果并退出 `0`**，仅写 syslog 告警，绝不误断 `usb0` 蜂窝上行；
- 绝不自动修改 `6677.db` 配额开关或跳过本地 `vnstat` 兜底。
