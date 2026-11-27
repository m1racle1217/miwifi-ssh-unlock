# AGENTS.md — 给 AI Agent 的操作手册（小米路由器 SSH 解锁）

> English TL;DR: This repo unlocks SSH (dropbear) on **stock Xiaomi/MiWiFi router firmware** without downgrading or opening the case.
> Steps for an agent: (1) `python unlock.py --check --web-password <web pw>` → (2) `python unlock.py --web-password <web pw> --root-password <new root pw>` → (3) `python router.py --script router/persist.sh` → (4) `python router.py --check`.
> Optional: `router/ota_off.sh` (disable firmware auto-upgrade) and `router/install_shellcrash.sh -- <subscription url>`.
> Everything is non-interactive; every command has a defined exit code (see §4). Only run this on a router the user owns.

本文件是给 AI Agent 看的。如果用户让你"解锁小米路由器 SSH / 改 root 密码 / 装 ShellCrash"，
**按本文件顺序执行即可，不需要再去找别的教程**。所有脚本都是非交互的，结果通过输出和退出码判断。

---

## 0. 原则（必须遵守）

1. 只操作用户**自己拥有并明确授权**的路由器。
2. **不要**刷机、恢复出厂、刷 OpenWrt、修改 Web 管理密码，除非用户明确要求。
3. **不要**反复尝试 Web 密码：密码错误时 `unlock.py` 会立即停止（退出码 2），多次失败会触发路由器登录限制。向用户确认后再试。
4. 密码尽量用环境变量传递（`MIWIFI_WEB_PW` / `MIWIFI_ROOT_PW`），不要写进日志或提交到仓库。
5. 固件在线升级会修补漏洞并关闭 SSH。解锁成功后**建议**（征得用户同意后）执行 `router/ota_off.sh` 关闭自动升级。
6. 任何一步失败，先看 §4 的退出码和 §5 的排错表，再决定重试还是向用户说明原因。不要盲目重复注入。

---

## 1. 环境

| 项目 | 要求 |
|---|---|
| 网络 | 电脑与路由器同一局域网（Wi‑Fi 即可），能打开 `http://192.168.31.1`；路由器**不要**开 AP 隔离 |
| Python | 3.8+。`unlock.py` 只用标准库 |
| SSH 库 | `router.py` 和解锁后的登录校验需要 `paramiko`（推荐）或 `ssh2-python`：`pip install -r requirements.txt` |
| 回连端口 | 路由器要从电脑拉取 stage 脚本，电脑必须放行 **入站 TCP**（默认 8000）。Windows 非管理员无法加规则，让用户以管理员执行：<br>`netsh advfirewall firewall add rule name="miwifi-ssh-unlock" dir=in action=allow protocol=TCP localport=8000`<br>或用 `--port` 指定一个已放行的端口 |
| 代理/VPN | 电脑上的代理软件（尤其 TUN 模式）会劫持局域网回连，执行期间先关闭 |

Windows 下如果 `pip install paramiko` 失败，`unlock.py` 仍可完成注入，但无法自动校验 SSH 登录（退出码会是 `5`，并提示安装 paramiko）。此时让用户用系统 ssh 手动登录验证：`ssh -o HostKeyAlgorithms=+ssh-rsa -o PubkeyAcceptedAlgorithms=+ssh-rsa root@<IP>`；后面的 `persist.sh` 等脚本仍然需要 SSH 库。

---

## 2. 变量

- `WEB_PW`：路由器 Web 后台（米家/小米路由器 App 或 `http://192.168.31.1`）的管理密码。
- `ROOT_PW`：用户想要的 SSH root 密码。用户没指定时，`unlock.py` 会自动生成 12 位密码并**只打印一次**——必须原样告诉用户。
- `IP`：路由器地址，默认 `192.168.31.1`。

---

## 3. 流程

### 第 1 步：探测（不改动路由器）

```bash
python unlock.py --check --web-password "<WEB_PW>"
```

输出：型号 / 固件版本 / 加密模式 / Web 登录是否成功 / 22 端口状态 / SSH 是否已可登录。
最后一行 `RESULT: CHECK OK` 表示可以继续。如果这一步就显示 `SSH 已经是解锁状态`，直接跳到第 3 步。

### 第 2 步：解锁（注入 + 启动 SSH + 改 root 密码）

```bash
# 方式 A：参数
python unlock.py --web-password "<WEB_PW>" --root-password "<ROOT_PW>"

# 方式 B：环境变量（推荐，不进 shell 历史）
MIWIFI_WEB_PW="<WEB_PW>" MIWIFI_ROOT_PW="<ROOT_PW>" python unlock.py      # PowerShell 用 $env:MIWIFI_WEB_PW="..."
```

- 成功：最后一行 `RESULT: SUCCESS  →  ssh -p 22 root@<IP>  密码: ...`，退出码 `0`。
- 已解锁：`RESULT: SUCCESS (already unlocked)`，退出码 `0`。若用户要换 root 密码，加 `--force` 重新执行。
- 脚本在路由器上做的事：`nvram set ssh_en=1/telnet_en=1`、生成 dropbear 主机密钥、把 `/etc/init.d/dropbear` 的 `channel="release"` 改成 `"debug"`、启动 dropbear、`passwd root`。
- 电脑需要临时开一个 HTTP 服务（默认 `0.0.0.0:8000`）供路由器拉取 stage，脚本结束自动关闭。

### 第 3 步：固化（重启后 SSH 仍可用）

```bash
python router.py --script router/persist.sh
```

看到 `PERSIST_DONE` 且退出码 `0` 即可。脚本做三件事：写入 `/data/auto_ssh/auto_ssh.sh`，注册 fw3 include `firewall.auto_ssh`，然后**重载一次防火墙做自检**（dropbear 被重新拉起 = 生效）。幂等，重复执行无害。

> 小米官方固件的 `/etc` 是内存文件系统，重启后对 `/etc/init.d/dropbear` 的修改会丢失，所以必须靠 fw3 include 在每次防火墙加载时重新打补丁。root 密码保存在 `/data/etc/shadow`，本身就能持久。

### 第 4 步：验证

```bash
python router.py --check                                   # 应输出 CHECK_OK
python router.py "cat /etc/openwrt_release; uname -a; df -h"   # 随便执行一条命令
```

然后建议用户**重启路由器**，等 2–3 分钟后再执行一次 `python router.py --check`。重启后仍能登录 = 全部完成。

### 可选 A：关闭固件自动升级（推荐）

```bash
python router.py --script router/ota_off.sh           # off（默认）/ on / status
```

做两件事：`uci set otapred.settings.auto=0`（等价于 App 里的"自动升级"开关），并注释掉 cron 里的 `otapredownload` 定时任务。都可逆：`... ota_off.sh -- on`。

### 可选 B：安装 ShellCrash（mihomo 内核，透明代理）

```bash
# 订阅 URL 必须是 Clash/mihomo 格式（含 proxies / proxy-groups）；第二个参数可选，是面板密码
python router.py --script router/install_shellcrash.sh -- "<订阅URL>" ["<面板密码>"]
```

- 自动选择安装目录（优先 `/data/other`，其次 `/data`、`/userdisk`；都在重启后保留），从 jsdelivr 镜像下载 ShellCrash 稳定版 + `arm64`/`armv7` 内核，默认 **Redir 模式 + redir_host DNS + 仅局域网**（最稳），安装 zashboard 面板，最后启动并打印 `INSTALL_DONE`。
- 成功后面板：`http://<IP>:9999/ui/`，混合代理端口 `7890`。
- 不传订阅（传 `-`）：只装壳，之后用户可在路由器 SSH 里执行 `crash` 命令进菜单导入。
- 副作用（要告知用户）：ShellCrash 自带的"软固化"会关闭 `stat_points`、注释 crontab 里的 `logrotate`/`sec_cfg_bak` 两行、删除 `/data/usr/log`。
- 想换 Tproxy/Tun 模式：用 `router.py` 修改 `/data/other/ShellCrash/configs/ShellCrash.cfg` 里的 `redir_mod=...` 后 `/etc/init.d/shellcrash restart`（`crash` 是交互菜单，Agent 不要直接运行）。

---

## 4. 退出码

| `unlock.py` 退出码 | 含义 | 下一步 |
|---|---|---|
| `0` | 成功（含"已解锁"） | 第 3 步 |
| `2` | Web 密码错误 / 无法登录 | 向用户确认密码（注意大小写、末尾标点、输入法），**不要连续重试** |
| `3` | 所有注入链都不存在或 stage 没跑完 | 见 §5‑2（固件可能已修补漏洞） |
| `4` | 路由器始终没有回连电脑拉取 stage | 见 §5‑1（防火墙 / AP 隔离 / lhost / VPN） |
| `5` | stage 执行了但 SSH 登不上 | 见 §5‑3 |
| `1` | 其他错误（参数、网络不通等） | 看上面的报错 |

| `router.py` 退出码 | 含义 |
|---|---|
| 远端命令的退出码 | 正常；脚本自己定义（`persist.sh` 成功为 0） |
| `254` | SSH 认证失败（root 密码不对）或连不上 22 端口 |
| `255` | 传输错误 / 没有可用的 SSH 库（`pip install paramiko`） |

`router.py` 用法：

```bash
python router.py "任意命令"                                 # 执行命令，退出码 = 远端退出码
python router.py --script 本地脚本.sh -- 参数1 参数2        # 把本地 sh 脚本送到路由器执行（自动转 LF）
python router.py --put 本地文件 /远程路径                   # 上传（二进制安全）
python router.py --get /远程路径 本地文件                   # 下载
MIWIFI_ROOT_PW="<ROOT_PW>" python router.py ...            # 不想每次输密码
```

---

## 5. 排错

### 5‑1 退出码 4：路由器没有回连

输出里会有 `回连记录:`（空）。按顺序检查：

1. **Windows 防火墙**（最常见）：非管理员会话无法自动加规则。让用户以管理员身份执行 §1 里的 `netsh` 命令，或 `--port` 换成一个已放行的端口。
2. **电脑 IP 选错**：有多个网卡（WSL/Docker/VPN 虚拟网卡）时 `--lhost` 可能猜错，手动指定电脑在路由器局域网中的 IP，例如 `--lhost 192.168.31.50`。
3. **AP 隔离 / 访客网络**：路由器开了"AP 隔离"或电脑连的是访客 Wi‑Fi，路由器无法访问电脑。
4. **电脑代理软件**：TUN/全局模式会拦截入站或改路由，先退出。

### 5‑2 退出码 3：漏洞不存在（固件已修补）

输出示例：`chain B: HTTP 404 ... set_global_enable`、`chain A: HTTP 404 ... set_macfilter_rules`。

说明该固件版本已修补两个注入点。**不要自行降级或刷机**。可向用户说明的选项：

- 用官方"小米路由器修复工具"降级到仍存在漏洞的旧版本（会清空所有配置、需要网线；不同型号可降级的版本不同，需另行查资料），之后再运行本工具。是否执行由用户决定。
- 等待新的解锁方法（见 §7 的上游项目）。

### 5‑3 退出码 5：stage 执行了但登录失败

1. `python unlock.py --check`：看 22 端口是否开放、用 ROOT_PW 和"SN 默认密码"能否登录。能登录 = 已成功（退出码 0）。
2. 端口没开：再执行一次第 2 步加 `--force`（幂等）。
3. 仍不行：`python router.py` 若能登录，执行 `sh /etc/init.d/dropbear start; netstat -ltn | grep ':22 '` 看报错。

### 5‑4 router.py 报 `没有可用的 SSH 后端`

`pip install paramiko`。Linux/macOS 没有 pip 权限时可安装 `sshpass` 使用系统 ssh。

### 5‑5 固件升级后 SSH 又没了

官方固件的升级会重置 `/etc` 并可能修补漏洞。先 `python unlock.py --check`：若 22 端口关着且注入链还在，重新执行第 2–3 步即可；若注入链已修补，见 §5‑2。

---

## 6. 工作原理（给 Agent 的背景知识）

小米官方固件的 LuCI 接口（`/cgi-bin/luci/;stok=<token>/api/...`）用 `hackCheck`（`XQSecureUtil.filterChars`）过滤参数中的 shell 特殊字符。本工具用到两个绕过：

- **链 B**（`api/device_security/local_access/set_global_enable`，参数 `mac`）：控制器用不带名字的 `luci.http.formvalue()` 取整张表，导致 `hackCheck`/MAC 校验被跳过；`mac` 只做了 `upper()`，随后被未转义地拼进 `os.execute("milog.sh -m '{...\"mac\":\"%s\"...}'")` 以 root 执行。限制：payload 不能含小写字母、`;`、`&`。因此 payload 只有 4 行，核心是用 `$PATH` 的 glob 展开拼出 `curl` 命令，把电脑上的 stage 脚本通过管道交给 shell 执行（路由器上不落盘）。
- **链 A**（`api/xqsystem/set_macfilter_rules`，参数 `name`）：`name` 在 hackCheck 白名单里，`XQFirewall.setMacFilter` 把它未加引号拼进 `/usr/sbin/macfilter ... rulename=<name>` → `os.execute`。限制：不能含 `;`，用 `&&` 串联；`option=0/add` 才会执行。

登录使用官方的 nonce 方案（`newEncryptMode=1` 时 sha256，否则 sha1）。stage 脚本做的事情见第 2 步。

实测记录：

| 型号 | 固件 | 链 B | 链 A |
|---|---|---|---|
| BE6500 Pro (RD08) | 1.1.123 (2026‑09) | ✅ | ❌ 404（路由已移除） |
| BE6500 Pro (RD08) | 1.1.96 | ✅（上游） | ✅（上游） |

上游统计的其它可解锁型号/固件见 §7。更新固件可能随时修补，以 `--check` + 实际结果为准。

---

## 7. 参考与致谢

- [leafnsand/xiaomi-rp01-root](https://github.com/leafnsand/xiaomi-rp01-root)（MIT）—— 链 B 的发现与实现、各型号/固件可利用性统计表
- [h2ls/xiaomi-rd08-ssh](https://github.com/h2ls/xiaomi-rd08-ssh) —— 链 A（RD08 hackCheck v3 绕过）、SSH 登录/校验思路
- [openwrt-xiaomi/xmir-patcher](https://github.com/openwrt-xiaomi/xmir-patcher) —— 老固件的解锁方案（`arn_switch`/`start_binding` 等，新固件已失效）
- [juewuy/ShellCrash](https://github.com/juewuy/ShellCrash) —— 原生固件可用的 mihomo 代理脚本

## 8. 文件

```
unlock.py                       解锁主程序（标准库，非交互）
router.py                       SSH 执行助手（执行命令 / 跑脚本 / 上传下载）
legacyssh.py                    paramiko 兼容老版 dropbear（ssh-rsa SHA1 主机密钥）的适配层
router/persist.sh               SSH 固化（fw3 include + dropbear 补丁），含自检
router/ota_off.sh               关闭/恢复固件自动升级
router/install_shellcrash.sh    一键安装 ShellCrash + mihomo 内核 + zashboard 面板
requirements.txt                paramiko
```
