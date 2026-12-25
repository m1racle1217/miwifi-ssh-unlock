# miwifi-ssh-unlock — 小米路由器 SSH 解锁（Agent 友好，非交互）

在**小米路由器官方固件**上解锁 SSH（dropbear）、设置 root 密码、重启不丢。
**不用降级、不用拆机、不用网线、全流程非交互**，专为"把仓库链接丢给 AI Agent 让它自己干完"而整理。
解锁后可选：关闭固件自动升级（保住 SSH）、一键安装 Clash 透明代理（ShellCrash + mihomo，导入订阅即用）。

> ⚠️ 仅限用于**你自己拥有**的路由器。解锁 SSH 意味着放弃官方保修范围内的系统完整性；操作有风险，后果自负。
> 作者及贡献者对任何设备损坏、数据丢失不承担责任。

## 怎么用（给 AI Agent 一句话）

支持任何能读网页、能跑命令的 Agent（Claude Code、Codex、Cursor、OpenClaw、各种 CLI Agent 均可）。把下面这段话发给它，换成你自己的信息即可：

```text
请先阅读 https://github.com/m1racle1217/miwifi-ssh-unlock/blob/main/AGENTS.md ，
把仓库 clone 到本地，严格按其中的流程帮我解锁小米路由器的 SSH。
路由器地址：192.168.31.1
Web 管理密码：<你的后台密码>
root 密码设为：<想要的密码>
解锁后帮我做固化、关闭固件自动升级。
最后问我要不要装 Clash 透明代理，需要的话我给你订阅链接；我说不需要就到此为止。
```

Agent 会依次执行：`unlock.py --check`（探测）→ `unlock.py`（解锁）→ `router.py --script router/persist.sh`（固化）→ `router.py --check`（验证）→ 可选 `router/ota_off.sh`（关闭固件自动升级）→ 可选 `router/install_shellcrash.sh`（安装 Clash，仅在你明确要装时）。
每一步的结果都通过输出与退出码表达，Agent 不需要猜。完整手册见 [AGENTS.md](AGENTS.md)。

## 手动使用

```bash
git clone https://github.com/m1racle1217/miwifi-ssh-unlock.git && cd miwifi-ssh-unlock
pip install -r requirements.txt            # paramiko，用于校验登录和后续脚本；Windows 装不上也能解锁

# 1) 探测（不改任何东西）
python unlock.py --check --web-password "<Web管理密码>"

# 2) 解锁 + 设置 root 密码（不传 --root-password 会自动生成并打印一次）
python unlock.py --web-password "<Web管理密码>" --root-password "<root密码>"

# 3) 固化（重启后仍可 SSH）
python router.py --script router/persist.sh

# 4) 验证
python router.py --check
ssh root@192.168.31.1          # 第一次运行 unlock.py 时已自动处理老路由器的 ssh-rsa 兼容问题

# 5) 可选：关闭固件自动升级（否则下次升级后 SSH 会失效；-- on 恢复）
python router.py --script router/ota_off.sh

# 6) 可选：安装 Clash 透明代理并导入订阅（不需要就跳过；填 "-" 先不导入订阅）
python router.py --timeout 600 --script router/install_shellcrash.sh --with router/sub_refresh.sh:/tmp/sub_refresh.sh -- "https://你的Clash订阅地址"
```

Clash 装好后：局域网里所有设备**不用做任何设置**即走代理，面板在 `http://192.168.31.1:9999/ui/`；换订阅重跑同一条命令即可；SSH 进路由器执行 `crash` 进菜单改模式。默认是最稳的 Redir(TCP) 模式，只代理 TCP 常用端口。

还带一个**订阅自愈**：机场更换节点域名时旧订阅会整体失效（表现为所有国外网站突然都打不开），脚本每 10 分钟检测一次，代理连续 30 分钟不通就自动重新拉订阅并重启，不用再手动处理。

Windows 防火墙不用自己操心：`unlock.py` 会先看本机哪些入站端口已放行，默认端口 8000 不通就自动改用已放行的端口；一个都没有时弹一次"用户账户控制"，点"是"即可自动加放行规则（不想弹窗加 `--fw-rule off`）。若中途弹出"Windows 安全中心警报"，点"允许访问"。

## 支持情况

- 适用：运行小米官方固件（MiWiFi / 米家路由器）的机型。两条注入链取决于固件版本而不是型号，用 `unlock.py --check` 一试便知。
- 实测：

| 型号 | 固件 | 结果 |
|---|---|---|
| 小米路由器 BE6500 Pro (RD08) | 1.1.123（2026‑09 版） | ✅ 解锁、固化、关闭自动升级全部验证通过 |
| 小米路由器 BE6500 Pro (RD08) | 1.1.96 | ✅（上游验证，链 A + 链 B） |

- 上游固件统计中可用的其它机型代号（以链 B 为主）：RP01、RP02、RP03、RP04、RP09、RN01、RN02、RN04、RD01、RD02、RD03V2 等（具体代号与固件版本的对应关系请查上游表格；BE7200 Pro 1.0.44 有网友实测可用）。
- 不适用：两条链都返回 404 的固件（已被修补）——见 FAQ。

## 工作原理

小米官方固件的 LuCI 接口（`/cgi-bin/luci/;stok=<token>/api/...`）用 `hackCheck`（`XQSecureUtil.filterChars`）过滤参数里的 shell 特殊字符，但有两条路绕过了它：

1. **链 B** `api/device_security/local_access/set_global_enable`：控制器用**不带名字**的 `luci.http.formvalue()` 取整张参数表，`hackCheck` 和 MAC 校验根本没跑；参数只做了 `upper()`，随后被原样拼进 `os.execute("milog.sh -m '{...\"mac\":\"%s\"...}'")` 以 root 执行。
   因为不能出现小写字母、`;`、`&`，payload 只有 4 行，靠 `$PATH` 的 glob 展开拼出 `curl`，把电脑上的脚本通过管道喂给 shell（路由器上不落盘）。
2. **链 A** `api/xqsystem/set_macfilter_rules`：参数 `name` 在白名单里不过滤，`XQFirewall.setMacFilter` 把它未加引号拼进 `/usr/sbin/macfilter ... rulename=<name>` → `os.execute`。

脚本在路由器上以 root 执行：`nvram set ssh_en=1`、生成 dropbear 主机密钥、把 `/etc/init.d/dropbear` 的 `channel="release"` 改成 `"debug"`、启动 dropbear、`passwd root`。
官方固件的 `/etc` 是内存盘，所以再用 fw3 include（`firewall.auto_ssh`）在每次防火墙加载时重新打补丁，实现重启固化。

登录采用官方的 nonce 方案（`newEncryptMode=1` 用 sha256，否则 sha1），`unlock.py` 不会反复尝试错误密码，避免触发登录限制。

## FAQ

**Q：`unlock.py` 退出码 3，两条链都 404？**
固件已修补。可选方案：用官方"小米路由器修复工具"降级到仍有漏洞的旧版（会清空配置、需要网线、不一定成功），或等新的解锁方法。**不要**让 Agent 自行降级刷机。

**Q：退出码 4，路由器没有回连？**
先看输出里关于防火墙的 `[i]` / `[!]` 行：电脑防火墙拦了入站（最常见；脚本会自动借用已放行端口或弹 UAC 加规则，UAC 被取消时按提示手动放行）、`--lhost` 选错网卡、路由器开了 AP 隔离、电脑开着 VPN/代理。按 AGENTS.md §5‑1 排查。

**Q：固件升级后 SSH 没了？**
官方升级会重置 `/etc` 并可能修补漏洞。先 `unlock.py --check`：注入链还在就重跑第 2、3 步；已被修补见上一条。所以建议解锁后执行 `ota_off.sh`。

**Q：`ssh root@192.168.31.1` 报 `Unable to negotiate ... no matching host key type found. Their offer: ssh-rsa`？**
端口其实是通的。路由器的 dropbear 很老，只会提供 ssh‑rsa（SHA‑1）主机密钥，而 OpenSSH 8.8+（Windows 11 自带的是 9.x）默认禁用了它。`unlock.py` 解锁成功后会自动检测，并把只针对这台路由器的放行配置写进 `~/.ssh/config`，之后直接 `ssh root@192.168.31.1` 输密码即可。手动写法：
`ssh -o HostKeyAlgorithms=+ssh-rsa -o PubkeyAcceptedAlgorithms=+ssh-rsa root@192.168.31.1`。
`persist.sh` 还会把路由器主机密钥持久化，重启后密钥不变，不会再弹 `REMOTE HOST IDENTIFICATION HAS CHANGED`。

**Q：不想装 Clash / 想卸载 Clash？**
Clash 是可选步骤，不装完全不影响 SSH 解锁。卸载：`python router.py "crash -u"`，再 `python router.py "uci delete firewall.ShellCrash; uci commit firewall; rm -rf /data/other/ShellCrash"`。

**Q：怎么还原成官方状态？**
```bash
python router.py "uci delete firewall.auto_ssh; uci commit firewall; rm -rf /data/auto_ssh; /etc/init.d/dropbear stop; nvram set ssh_en=0; nvram set telnet_en=0; nvram commit"
```
重启后 `/etc` 恢复原样。root 密码保留（`/data/etc/shadow`），如需恢复出厂请在 App 里操作。电脑上 `~/.ssh/config` 里 `miwifi-ssh-unlock` 标记之间的几行可以手动删掉。

## 致谢

- [leafnsand/xiaomi-rp01-root](https://github.com/leafnsand/xiaomi-rp01-root)（MIT）—— 链 B 的发现、实现与固件统计
- [h2ls/xiaomi-rd08-ssh](https://github.com/h2ls/xiaomi-rd08-ssh) —— 链 A（RD08 hackCheck v3 绕过）
- [openwrt-xiaomi/xmir-patcher](https://github.com/openwrt-xiaomi/xmir-patcher) —— 老固件解锁方案，SN 默认密码算法
- [juewuy/ShellCrash](https://github.com/juewuy/ShellCrash)（GPL‑3.0，独立项目，本仓库仅自动调用其官方安装脚本）—— Clash 透明代理

## License

[MIT](LICENSE)
