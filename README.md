# sing-box-merlin

在 Asuswrt-Merlin 路由器上按设备启用 sing-box 透明代理。
你可以在路由器管理页面上传配置、切换节点和查看日志。

插件支持 IPv4 和 IPv6。
它管理透明代理、DNS、防火墙规则和进程。
你需要自行准备 sing-box JSON 配置。

## 安装条件

| 环境 | 要求 |
| --- | --- |
| 路由器 | Asuswrt-Merlin，`uname -m` 输出 `aarch64` |
| 固件 | 启用 JFFS 自定义脚本和 SSH |
| 存储 | 安装 Entware，确认 `/opt/bin` 存在 |
| 网络 | 需要 `ip`、`ipset`、`iptables` 和 TPROXY 支持 |
| IPv6 | 还需要 `ip6tables`、IPv6 TPROXY 和 IPv6 策略路由 |
| 下载与校验 | 路由器需要 `curl`、`sha256sum` 和 `tar` |
| 构建电脑 | Go 1.22 或更高版本、POSIX shell、`tar` 和 `ssh` |

安装前请备份路由器设置和已有配置。
安装器会修改 `/jffs/scripts` 里的启动和防火墙钩子。
插件脚本位于 `/jffs/addons/singbox`。
程序和配置位于 `/opt/share/singbox`。

## 安装插件

1. 在项目根目录编译 Linux ARM64 版辅助程序。

   ```sh
   ./build.sh
   ```

2. 把示例中的 SSH 目标改为你的管理账号和路由器地址。
   在同一个终端执行以下命令。

   ```sh
   ROUTER='admin@router.example'
   COPYFILE_DISABLE=1 tar -C singbox -czf - \
     install.sh uninstall.sh singbox.sh web/singbox.asp bin/sbhelper |
     ssh "$ROUTER" '
       set -eu
       pkg=$(mktemp -d /tmp/singbox-pkg.XXXXXX)
       trap "rm -rf \"\$pkg\"" EXIT
       tar -C "$pkg" -xzf -
       sh "$pkg/install.sh"
     '
   ```

   安装器从 GitHub 查询 sing-box 最新正式版。
   下载后，安装器校验发布信息中的 SHA-256。
   若路由器已安装同一版本，安装器跳过下载。

   离线安装时，请先自行核对本地安装包的 SHA-256。
   将官方 `linux-arm64-musl` 包复制到路由器。
   在上述命令中，给 `install.sh` 追加该包的绝对路径。
   安装器不校验本地包的摘要。

3. 打开路由器管理页面，选择「工具 → sing-box」。
   在「配置管理」中选择 JSON 文件，点击「上传配置」。
   若配置引用本地规则集，请先按下文推送配置和规则集。

4. 在「接管设备」中勾选需要代理的设备地址。
   你可以按设备名称、IP 或 MAC 地址搜索。
   如果设备使用 IPv6，请打开「接管 IPv6」。
   打开「启用代理」，点击「应用设置」。

5. 确认页面顶部显示「运行中」，展开「接管范围」核对地址。
   如果设备使用 IPv6，请同时检查 IPv6 状态。
   如有错误，请在「日志」中查看事件日志。

首次安装默认停用插件。重新安装保留已有启用设置。

## 配置和本地规则集

页面上传只发送 JSON 配置。
插件会检查本地规则文件，再运行 `sing-box check`。
校验通过后，插件才会替换配置。

如果需要一起更新规则集，请在电脑上使用 `push.sh`。
该脚本需要 `jq`、`sha256sum` 和 `tar`。
配置中的本地规则集路径应为 `rules/<文件名>`。
文件名只能包含英文字母、数字、点、下划线和连字符。
脚本接受 `.json` 和 `.srs` 文件。

1. 把配置保存到 `config.json`，把规则文件放入 `rules/`。
2. 指定 SSH 目标后推送。

   ```sh
   ./push.sh config.json rules "$ROUTER"
   ```

脚本只打包配置引用的本地规则文件。
若源目录包含 `manifest.json`，脚本会核对文件摘要。
脚本为打包文件生成 SHA-256 清单。
路由器会用此清单校验规则文件。

只生成配置包时，执行以下命令。

```sh
./push.sh --bundle config.tgz config.json rules
```

**配置包可能含有节点密码和私钥。**
脚本将配置包权限设为 `0600`。请勿公开配置包。

整包安装会替换路由器上的整个 `rules/` 目录。
插件保留上一份 `config.prev.json` 和 `rules.prev/`。
如果新配置启动失败，插件会尝试恢复上一份配置。

## 运行设置

在「策略组」中选择节点后，页面自动提交切换请求。
修改「接管设备」或「运行设置」后，请点击「应用设置」。

| 设置 | 默认值 | 行为 |
| --- | --- | --- |
| 运行模式 | 规则分流 | 还可选择全部直连或全部代理 |
| IPv6 接管 | 关闭 | 关闭时，设备的原生 IPv6 流量可绕过代理 |
| 路由器自身 | 关闭 | 开启后，插件也处理路由器发出的流量 |
| 局域网代理 | 关闭 | 开启后，HTTP 和 SOCKS5 共用局域网端口 7890 |
| DNS 解析 | 双栈优先 IPv4 | 关闭 IPv6 接管时，插件只返回 IPv4 地址 |
| 阻止 QUIC | 开启 | 插件对代理路由添加 QUIC 拒绝规则 |
| 大陆 IP 直连 | 关闭 | 开启后，全局模式也会直连匹配的真实 IP |
| UDP 默认接收缓冲区 | 系统默认 | 可选 512 KiB、1 MiB、2 MiB 或 4 MiB |
| 日志级别 | 警告 | 还可选择错误、信息或调试 |

启用 IPv6 时，建议按 MAC 地址选择设备。
这能减少临时 IPv6 地址变化对设备匹配的影响。
如果内核不支持 IPv6 DNS 重定向，插件会使用 `reject-local`。
此模式下，设备需要可用的 IPv4 DNS。

大陆 IP 直连需要 `rules/skk-ip-china.json`。
启用 IPv6 接管时还需要 `rules/skk-ip-china-ipv6.json`。
切换 UDP 缓冲区会影响路由器新建的 UDP 套接字。
停用或卸载插件时，插件会尝试恢复原值。

### 端口和路由

插件从上传的配置生成 `/tmp/singbox/config.run.json`。
插件会替换 `tun`、`redirect`、`tproxy` 和 `mixed` 入站。
插件也会移除占用下表入站标签的配置。
请检查其他入站的监听地址和认证设置。

| 用途 | 地址和端口 |
| --- | --- |
| `tproxy-in` | `0.0.0.0:7893` |
| `dns-in` | `0.0.0.0:7853` |
| `tproxy-in-v6` | `[::1]:7894` |
| `dns-in-v6` | `[::]:7854`，仅限 `nat-redirect` |
| `mixed-in` | 局域网地址和用户指定的端口 |
| Clash API | 路由器局域网地址的 9090 端口 |

插件使用策略路由表和优先级 `1717`。
透明代理标记为 `0x10000/0xff0000`。
插件将 `route.default_mark` 设为 `131072`。
安装前请检查其他插件是否占用相同资源。

### 密钥和管理权限

1. 局域网代理默认关闭。
   如果启用，请在共享网络上设置用户名和密码。
   两项都留空时，局域网设备可免认证使用代理。

2. 插件将 API 密钥保存在 `/opt/share/singbox/api.secret`。
   文件权限为 `0600`。页面不显示现有密钥。
   在「配置管理」的「API secret」中输入新密钥并保存。
   插件启用时，保存密钥会重启 sing-box。
   密钥长度为 8 至 64 个字符。
   可用字符为英文字母、数字和 `._~-`。
   请在外部面板中手动输入密钥。

3. 从旧版本升级后，请更换 API 密钥。
   旧版本曾将密钥写入状态文件和面板链接。
   升级会保留已保存的局域网代理设置。

4. 请限制管理页面和 API 的访问范围。
   状态文件和日志可能含有设备地址和节点名称。
   请勿将管理端口直接暴露到互联网。

## 更新与卸载

在「配置管理」中点击「检查更新」，或在路由器上执行以下命令。

```sh
sh /jffs/addons/singbox/singbox.sh check-update
sh /jffs/addons/singbox/singbox.sh upgrade
```

`upgrade` 只更新 sing-box。更新插件请重新执行安装步骤。
升级程序按版本是否相同决定是否替换。
最新正式版可能低于已安装的预发布版。
若旧程序正在运行，新程序启动失败时插件会尝试回滚。
若旧程序未运行，插件会保留新程序。

卸载插件并保留 `/opt/share/singbox` 中的数据。

```sh
sh /jffs/addons/singbox/uninstall.sh
```

加上 `--purge` 会删除该目录及其配置、密钥、日志和程序。
请先备份所需文件。

## 本地验证

测试使用 Node.js、Go、`/bin/dash`、`jq`、`tar`、`sha256sum` 和 `shasum`。
测试在临时目录中模拟路由器命令和 sing-box 进程。

```sh
node --test tests/verify.mjs
```

## 许可证

[GNU General Public License v3.0](LICENSE)
