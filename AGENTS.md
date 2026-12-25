# AGENTS.md — 给 AI Agent 的操作手册（小米路由器 SSH 解锁）

> English TL;DR: This repo unlocks SSH (dropbear) on **stock Xiaomi/MiWiFi router firmware** without downgrading or opening the case.
> Steps for an agent: (1) `python unlock.py --check --web-password <web pw>` → (2) `python unlock.py --web-password <web pw> --root-password <new root pw>` → (3) `python router.py --script router/persist.sh` → (4) `python router.py --check`.
> Optional (ask the user first): `router/ota_off.sh` (disable firmware auto-upgrade so the unlock survives) and `router/install_shellcrash.sh` (Clash/mihomo transparent proxy — only if the user explicitly wants it and has a subscription URL).
> Everything is non-interactive; every command has a defined exit code (see §4). Only run this on a router the user owns.

本文件是给 AI Agent 看的。如果用户让你"解锁小米路由器 SSH / 开 SSH / 改 root 密码"，
**按本文件顺序执行即可，不需要再去找别的教程**。所有脚本都是非交互的，结果通过输出和退出码判断。

---

## 0. 原则（必须遵守）

1. 只操作用户**自己拥有并明确授权**的路由器。
2. **不要**刷机、恢复出厂、刷 OpenWrt、修改 Web 管理密码，除非用户明确要求。
3. **不要**反复尝试 Web 密码：密码错误时 `unlock.py` 会立即停止（退出码 2），多次失败会触发路由器登录限制。向用户确认后再试。
4. 密码尽量用环境变量传递（`MIWIFI_WEB_PW` / `MIWIFI_ROOT_PW`），不要写进日志或提交到仓库。
5. 固件在线升级会修补漏洞并关闭 SSH。解锁成功后**建议**（征得用户同意后）执行 `router/ota_off.sh` 关闭自动升级。
6. 任何一步失败，先看 §4 的退出码和 §5 的排错表，再决定重试还是向用户说明原因。不要盲目重复注入。
7. **Clash（透明代理）是可选项**：只有用户明确说"要装"才执行第 5 步；用户说不用、不回答，或没有订阅链接，就到"解锁 SSH"为止，不要自作主张安装。

---

## 1. 环境

| 项目 | 要求 |
|---|---|
| 网络 | 电脑与路由器同一局域网（Wi‑Fi 即可），能打开 `http://192.168.31.1`；路由器**不要**开 AP 隔离 |
| Python | 3.8+。`unlock.py` 只用标准库 |
| SSH 库 | `router.py` 和解锁后的登录校验需要 `paramiko`（推荐）或 `ssh2-python`：`pip install -r requirements.txt` |
| 回连端口 | 路由器要从电脑拉取一段脚本，电脑必须放行 **入站 TCP**。`unlock.py` 会自动处理：默认用 8000；本机防火墙没放行时，自动改用一个已放行的端口；都没有时弹一次 UAC 加规则。**运行前告诉用户**：可能弹出"用户账户控制"（点"是"）或"Windows 安全中心警报"（点"允许访问"）。不想弹窗加 `--fw-rule off`；自己指定端口用 `--port` |
| VPN/代理软件 | 电脑上的 VPN、加速器、代理软件（尤其 TUN 模式）会劫持局域网回连，执行期间先关闭 |

如果 `pip install paramiko` 失败：`unlock.py` 仍可完成注入，但无法自动校验 SSH 登录（退出码会是 `5`，并提示安装 paramiko）。此时让用户用系统 ssh 手动登录验证：`ssh -o HostKeyAlgorithms=+ssh-rsa -o PubkeyAcceptedAlgorithms=+ssh-rsa root@<IP>`；后面的 `persist.sh` 等脚本仍然需要 SSH 库。

---

## 2. 变量

- `WEB_PW`：路由器 Web 后台（`http://192.168.31.1` 或小米路由器 App）的管理密码。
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
- 电脑会临时开一个 HTTP 服务（默认 `0.0.0.0:8000`）供路由器拉取脚本，脚本结束自动关闭。

### 第 3 步：固化（重启后 SSH 仍可用）

```bash
python router.py --script router/persist.sh
```

看到 `PERSIST_DONE` 且退出码 `0` 即可。脚本做三件事：写入 `/data/auto_ssh/auto_ssh.sh`，注册 fw3 include `firewall.auto_ssh`，然后**重载一次防火墙做自检**（dropbear 被重新拉起 = 生效）。幂等，重复执行无害。

> 小米官方固件的 `/etc` 是内存文件系统，重启后对 `/etc/init.d/dropbear` 的修改会丢失，所以必须靠 fw3 include 在每次防火墙加载时重新打补丁。root 密码保存在 `/data/etc/shadow`，本身就能持久。

### 第 4 步：验证

```bash
python router.py --check                                   # 应输出 SSH OK
python router.py "cat /etc/openwrt_release; uname -a; df -h"   # 随便执行一条命令
```

然后建议用户**重启路由器**，等 2–3 分钟后再执行一次 `python router.py --check`。重启后仍能登录 = 全部完成。

### 可选：关闭固件自动升级（推荐）

```bash
python router.py --script router/ota_off.sh           # off（默认）/ on / status
```

做两件事：`uci set otapred.settings.auto=0`（等价于 App 里的"自动升级"开关），并注释掉 cron 里的 `otapredownload` 定时任务。都可逆：`... ota_off.sh -- on`。不关闭的话，下次固件升级后 SSH 会失效。

### 第 5 步（可选）：安装 Clash —— 必须先问用户

解锁、固化、验证都完成后，**问用户一句**，例如：

> SSH 已经解锁好了。需要我顺便装上 Clash 透明代理吗？装的话整个局域网的设备不用做任何设置就能走代理；需要你提供一个 Clash 订阅链接。

- 用户说**不用 / 不置可否** → 到此为止，汇报解锁结果即可，**不要安装**。
- 用户说**要装** → 向用户要**订阅链接**（Clash/V2Ray 订阅 URL，机场一般以 `http(s)://.../link?...` 或 `.../sub?...` 形式提供）。没有订阅链接时可以先装好（填 `-`，此时是"全部直连"的占位配置），之后再导入。

```bash
python router.py --timeout 600 --script router/install_shellcrash.sh --with router/sub_refresh.sh:/tmp/sub_refresh.sh -- "<订阅URL 或 ->"
```

- 成功：最后一行 `INSTALL_DONE`，退出码 `0`。输出里有内核版本、透明代理规则条数、面板地址 `http://<路由器IP>:9999/ui/`，以及一行"已启用订阅自愈"。
- 验证（在电脑上，不设任何代理）：`curl -I -m 10 http://www.gstatic.com/generate_204` 返回 `204`，国内站点仍能打开；浏览器打开面板地址能看到节点。
- 失败看输出里的 `[shellcrash] 错误:` 一行：`订阅下载失败（HTTP 400/403…）` 是订阅地址无效或过期（让用户核对/换一个）；`安装包下载失败` 是路由器访问不了 jsdelivr/GitHub；`CrashCore 没有启动` 看日志 `python router.py "tail -50 /tmp/ShellCrash/ShellCrash.log"`。
- 脚本是幂等的：换订阅、重装都是同一条命令。它做的事：安装 ShellCrash（stable）到持久分区（默认 `/data/other/ShellCrash`，空间不够自动换 `/data`、`/userdisk`）、下载 mihomo 内核、写入 **Redir(TCP) + redir_host + 代理局域网 + iptables** 这套最稳的配置（所有 BE 系列实测可用）、导入订阅、恢复被 ShellCrash 安装器删掉的 SSH 固化 include、部署订阅自愈（见下）、启动并自检。重启后 ShellCrash 会自动启动。
- **订阅自愈**（`router/sub_refresh.sh`，cron 每 10 分钟一次）：机场换节点域名会让旧订阅整体失效（所有代理连接 `dns resolve failed`），ShellCrash 自己不会重新拉订阅。自愈脚本检测到代理连续 30 分钟不通就重新下载订阅，内容有变化才重启 ShellCrash（6 小时内最多一次）。查看/手动：`python router.py "sh /data/other/ShellCrash/task/sub_refresh.sh status"` / `force`；日志在路由器 `/tmp/ShellCrash/sub_refresh.log`。不想启用：安装时不加 `--with ...`，或删除 crontab 里含 `sub_refresh.sh` 的那一行。
- 面板默认无密码，只在局域网监听；需要的话第二个参数传面板密码。常用操作：SSH 进路由器执行 `crash` 进入菜单（切换模式、换订阅、装面板等）。
- 告知用户副作用：ShellCrash 自带的"软固化"会关闭小米的统计上报（`stat_points`）、注释掉日志轮转的 cron 行；仅代理 TCP 常用端口（22/80/443/8080/8443），UDP（如游戏、部分 QUIC）不走代理。

---

## 4. 退出码

| `unlock.py` 退出码 | 含义 | 下一步 |
|---|---|---|
| `0` | 成功（含"已解锁"） | 第 3 步 |
| `2` | Web 密码错误 / 无法登录 | 向用户确认密码（注意大小写、末尾标点、输入法），**不要连续重试** |
| `3` | 所有注入链都不存在或脚本没跑完 | 见 §5‑2（固件可能已修补漏洞） |
| `4` | 路由器始终没有回连电脑 | 见 §5‑1（防火墙 / AP 隔离 / lhost / VPN） |
| `5` | 脚本执行了但 SSH 登不上 | 见 §5‑3 |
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
python router.py --script 本地脚本.sh --with 本地文件:/远程路径 -- 参数   # 先上传附属文件（可重复 --with），再执行脚本
python router.py --put 本地文件 /远程路径                   # 上传（二进制安全）
python router.py --get /远程路径 本地文件                   # 下载
MIWIFI_ROOT_PW="<ROOT_PW>" python router.py ...            # 不想每次输密码
```

---

## 5. 排错

### 5‑1 退出码 4：路由器没有回连

输出里会有 `回连记录:`（空）。按顺序检查：

1. **Windows 防火墙**（最常见）：先看 `unlock.py` 输出里关于防火墙的 `[i]` / `[!]` 行。若显示"自动放行未成功"（UAC 被取消），让用户以管理员身份执行
   `netsh advfirewall firewall add rule name="miwifi-ssh-unlock" dir=in action=allow protocol=TCP localport=8000` 后重跑，或 `--port` 指定一个已放行的端口。
   如果用户之前在"Windows 安全中心警报"里点过"取消"，防火墙里会多一条针对 python.exe 的**阻止**规则——`unlock.py` 检测到后会在 UAC 那一步一并删除。
2. **电脑 IP 选错**：有多个网卡（WSL/Docker/VPN 虚拟网卡）时 `--lhost` 可能猜错，手动指定电脑在路由器局域网中的 IP，例如 `--lhost 192.168.31.50`。
3. **AP 隔离 / 访客网络**：路由器开了"AP 隔离"或电脑连的是访客 Wi‑Fi，路由器无法访问电脑。
4. **电脑 VPN/代理软件**：TUN/全局模式会拦截入站或改路由，先退出。

### 5‑2 退出码 3：漏洞不存在（固件已修补）

输出示例：`注入链 B` 下出现 `接口不存在（该固件没有这条路由）`，链 A 同样 404。

说明该固件版本已修补两个注入点。**不要自行降级或刷机**。可向用户说明的选项：

- 用官方"小米路由器修复工具"降级到仍存在漏洞的旧版本（会清空所有配置、需要网线；不同型号可降级的版本不同，需另行查资料），之后再运行本工具。是否执行由用户决定。
- 等待新的解锁方法（见 §7 的上游项目）。

### 5‑3 退出码 5：脚本执行了但登录失败

1. `python unlock.py --check`：看 22 端口是否开放、用 ROOT_PW 和"SN 默认密码"能否登录。能登录 = 已成功（退出码 0）。
2. 端口没开：再执行一次第 2 步加 `--force`（幂等）。
3. 仍不行：`python router.py` 若能登录，执行 `sh /etc/init.d/dropbear start; netstat -ltn | grep ':22 '` 看报错。

### 5‑4 router.py 报 `没有可用的 SSH 后端`

`pip install paramiko`。Linux/macOS 没有 pip 权限时可安装 `sshpass` 使用系统 ssh。

### 5‑5 固件升级后 SSH 又没了

官方固件的升级会重置 `/etc` 并可能修补漏洞。先 `python unlock.py --check`：若 22 端口关着且注入链还在，重新执行第 2–3 步即可；若注入链已修补，见 §5‑2。

### 5‑6 用户自己 `ssh root@路由器` 报 `no matching host key type found. Their offer: ssh-rsa`

**端口是通的**，是客户端的问题：路由器上的 dropbear 很老，只会提供 `ssh-rsa`（SHA‑1）主机密钥，而 OpenSSH 8.8+（Windows 11 自带的 9.x 也是）默认禁用了它。`unlock.py` 成功后会自动检测这一点，必要时把一段只针对该路由器的 `Host` 配置写进 `~/.ssh/config`（`HostKeyAlgorithms +ssh-rsa`），之后用户直接 `ssh root@<IP>` 输密码即可；不想让它改配置就加 `--ssh-config off`。手动连接的写法：

```bash
ssh -o HostKeyAlgorithms=+ssh-rsa -o PubkeyAcceptedAlgorithms=+ssh-rsa root@<IP>
```

另外 `persist.sh` 会把路由器的主机密钥持久化，重启后密钥不变，不会再出现 `REMOTE HOST IDENTIFICATION HAS CHANGED`。万一出现（比如之前用别的方式解锁过），执行 `python unlock.py --check --web-password "<WEB_PW>"` 即可：它会自动清掉 known_hosts 里的旧记录并重新记录新密钥（等价于手动 `ssh-keygen -R <IP>`）。

### 5‑7 ShellCrash（第 5 步）常见问题

| 现象 | 原因 / 处理 |
|---|---|
| `订阅下载失败（HTTP 400/403/…）` | 订阅地址无效、过期或格式不对（要 Clash 订阅）。让用户核对或换链接后重跑同一条命令 |
| `CrashCore 没有启动` | `python router.py "tail -50 /tmp/ShellCrash/ShellCrash.log"`；有 `/tmp/ShellCrash/error.yaml` 说明配置有错（一般是订阅里有重复键） |
| 面板打开空白 | 浏览器强刷（Ctrl+F5）；或 `python router.py --script router/install_shellcrash.sh -- -` 重装面板 |
| 所有代理网站都打不开、国内正常，日志里 `connect error: dns resolve failed` / `couldn't find ip` | 机场换了节点域名（或停服），路由器上保存的旧订阅整体失效。自愈脚本会在约 30 分钟内自动刷新订阅并重启；立即处理：`python router.py "sh /data/other/ShellCrash/task/sub_refresh.sh force"`。若下载到的订阅仍是 "The following link doesn't contain any valid node info"（HTTP 400），是机场账号/服务端问题，让用户去服务商处确认并要新订阅链接 |
| 临时想让某个网站直连 | 把 `- DOMAIN-SUFFIX,example.com,DIRECT` 加进路由器 `/data/other/ShellCrash/yamls/rules.yaml`（优先级高于订阅规则），再 `python router.py "/data/other/ShellCrash/start.sh restart"` |
| 网络变慢 / 想换模式 | SSH 进路由器执行 `crash` → 菜单里切换 Redir/Tun/Tproxy、更换订阅 |
| 卸载 | `python router.py "crash -u"`（如提示找不到命令：`sh /data/other/ShellCrash/menu.sh`），再做 `uci delete firewall.ShellCrash; uci commit firewall; rm -rf <安装目录>` |

---

## 6. 工作原理（给 Agent 的背景知识）

小米官方固件的 LuCI 接口（`/cgi-bin/luci/;stok=<token>/api/...`）用 `hackCheck`（`XQSecureUtil.filterChars`）过滤参数中的 shell 特殊字符。本工具用到两个绕过：

- **链 B**（`api/device_security/local_access/set_global_enable`，参数 `mac`）：控制器用不带名字的 `luci.http.formvalue()` 取整张表，导致 `hackCheck`/MAC 校验被跳过；`mac` 只做了 `upper()`，随后被未转义地拼进 `os.execute("milog.sh -m '{...\"mac\":\"%s\"...}'")` 以 root 执行。限制：payload 不能含小写字母、`;`、`&`。因此 payload 只有 4 行，核心是用 `$PATH` 的 glob 展开拼出 `curl` 命令，把电脑上的脚本通过管道交给 shell 执行（路由器上不落盘）。
- **链 A**（`api/xqsystem/set_macfilter_rules`，参数 `name`）：`name` 在 hackCheck 白名单里，`XQFirewall.setMacFilter` 把它未加引号拼进 `/usr/sbin/macfilter ... rulename=<name>` → `os.execute`。限制：不能含 `;`，用 `&&` 串联；`option=0/add` 才会执行。

登录使用官方的 nonce 方案（`newEncryptMode=1` 时 sha256，否则 sha1）。路由器上执行的脚本做的事见第 2 步。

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
- [openwrt-xiaomi/xmir-patcher](https://github.com/openwrt-xiaomi/xmir-patcher) —— 老固件的解锁方案（`arn_switch`/`start_binding` 等，新固件已失效）、SN 默认密码算法

## 8. 文件

```
unlock.py                 解锁主程序（标准库，非交互）
router.py                 SSH 执行助手（执行命令 / 跑脚本 / 上传下载）
legacyssh.py              paramiko 兼容老版 dropbear（ssh-rsa SHA1 主机密钥）的适配层
router/persist.sh         SSH 固化（fw3 include + dropbear 补丁 + 主机密钥持久化），含自检
router/ota_off.sh         关闭/恢复固件自动升级
router/install_shellcrash.sh  可选：安装 ShellCrash（mihomo 内核）并导入订阅，透明代理
router/sub_refresh.sh      可选：订阅自愈（代理持续不通时自动刷新订阅），由 install_shellcrash.sh 部署
requirements.txt          paramiko
```
