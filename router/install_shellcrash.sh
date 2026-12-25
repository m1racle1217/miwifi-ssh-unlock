#!/bin/sh
# install_shellcrash.sh — 在小米官方固件上非交互安装 ShellCrash（mihomo 内核）并导入订阅。
#
# 用法：python router.py --script router/install_shellcrash.sh -- "https://你的订阅URL" ["面板密码"] ["安装目录"]
#       订阅URL  必填；填 "-" 表示先不导入（写入“全部直连”的占位配置），之后带订阅地址重跑本脚本即可导入
#       面板密码  可选；默认不带密码（面板只监听局域网 9999 端口）
#       安装目录  可选；默认自动挑选空间 >= 60MB 的持久分区（/data/other → /data → /userdisk）
#
# 做了什么（幂等，可重复执行）：
#   1. 下载 ShellCrash(stable) 安装包并解压到 /tmp/SC_tmp，以 CRASHDIR=<安装目录> 非交互执行 init.sh
#   2. 下载 mihomo 内核到 <安装目录>/CrashCore.tar.gz（ShellCrash 启动时自动解压）
#   3. 可选：GeoData(cn_mini.mmdb / geosite.dat)、zashboard 面板
#   4. 写入配置：Redir(TCP) + redir_host + 代理局域网 + iptables
#   5. 导入订阅到 yamls/config.yaml，并记录到配置里以便以后在线更新
#   6. 恢复被 init.sh 删掉的 SSH 固化 include（如果之前跑过 persist.sh），启动并自检
#   7. 若同目录下带有 sub_refresh.sh（用 router.py --with 上传），部署"订阅自愈"：每 10 分钟检测代理，
#      连续 30 分钟不通就重新拉订阅（机场换节点域名导致整体失效时可自动恢复）
#
# 推荐（带订阅自愈）：
#   python router.py --timeout 600 --script router/install_shellcrash.sh \
#       --with router/sub_refresh.sh:/tmp/sub_refresh.sh -- "<订阅URL>"
set +u   # ShellCrash 自带脚本（set_config.sh 等）会引用未定义的位置参数，不能开 -u
say() { echo "[shellcrash] $*"; }
die() { echo "[shellcrash] 错误: $*"; exit 1; }

SUB_URL="${1:-}"
PANEL_SECRET="${2:-}"
CD="${3:-}"
[ "$(id -u)" = "0" ] || die "需要 root 权限执行"
[ -n "$SUB_URL" ] || die "用法: install_shellcrash.sh <订阅URL|-> [面板密码] [安装目录]"
command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1 || die "路由器上没有 curl/wget"

# ------------------------------------------------------------------ 工具函数
dl() { # dl <url> <dest>  下载失败返回非 0
    if command -v curl >/dev/null 2>&1; then
        curl -kfsSL -m 120 --retry 1 -o "$2" "$1" 2>/dev/null && return 0
    fi
    if command -v wget >/dev/null 2>&1; then
        wget -q -T 120 -O "$2" "$1" 2>/dev/null && return 0
    fi
    return 1
}
dl_any() { # dl_any <dest> <url>...  依次尝试多个镜像；成功时 USED_URL=成功的地址
    _dest="$1"; shift
    USED_URL=""
    for _u in "$@"; do
        rm -f "$_dest"
        if dl "$_u" "$_dest" && [ -s "$_dest" ]; then say "下载OK: $_u"; USED_URL="$_u"; return 0; fi
    done
    rm -f "$_dest"; return 1
}
free_kb() { df -Pk "$1" 2>/dev/null | awk 'END{print $4}'; }

MIRRORS_SCRIPT="https://testingcf.jsdelivr.net/gh/juewuy/ShellCrash@stable https://fastly.jsdelivr.net/gh/juewuy/ShellCrash@stable https://cdn.jsdelivr.net/gh/juewuy/ShellCrash@stable https://raw.githubusercontent.com/juewuy/ShellCrash/stable"
MIRRORS_BIN="https://testingcf.jsdelivr.net/gh/juewuy/ShellCrash@update https://fastly.jsdelivr.net/gh/juewuy/ShellCrash@update https://cdn.jsdelivr.net/gh/juewuy/ShellCrash@update https://raw.githubusercontent.com/juewuy/ShellCrash/update"
urls_script=""; for m in $MIRRORS_SCRIPT; do urls_script="$urls_script $m/ShellCrash.tar.gz"; done

# ------------------------------------------------------------------ 0. 选安装目录
if [ -z "$CD" ]; then
    for d in /data/other /data /userdisk; do
        if [ -d "$d" ] && [ "$(free_kb "$d")" -ge 61440 ] 2>/dev/null; then CD="$d/ShellCrash"; break; fi
    done
fi
[ -n "$CD" ] || die "没有找到剩余空间 >= 60MB 的持久分区（/data/other、/data、/userdisk），请用第三个参数指定安装目录"
case "$CD" in /tmp/*|/opt/*|/sys/*|/etc/*) die "安装目录不能放在 $CD（重启即丢失）";; esac
say "安装目录: $CD  (剩余 $(( $(free_kb "$(dirname "$CD")" 2>/dev/null || echo 0) / 1024 )) MB)"

# ------------------------------------------------------------------ 1. 安装脚本
WORK=/tmp/sc_install
rm -rf "$WORK" /tmp/SC_tmp && mkdir -p "$WORK" /tmp/SC_tmp
trap 'rm -rf /tmp/SC_tmp' EXIT   # 中途失败也清掉解压目录；$WORK 里的 init.log 留着便于排错，下次安装会重建
dl_any "$WORK/ShellCrash.tar.gz" $urls_script || die "ShellCrash 安装包下载失败（路由器能否访问 jsdelivr？）"
tar -tzf "$WORK/ShellCrash.tar.gz" >/dev/null 2>&1 || die "安装包损坏"
tar -zxf "$WORK/ShellCrash.tar.gz" -C /tmp/SC_tmp/ || die "解压失败"
[ -f /tmp/SC_tmp/init.sh ] || die "安装包里没有 init.sh"
# 记住真正可用的脚本镜像（init.sh 会把它写进配置，以后在线升级用）
BASE_URL="${USED_URL%/ShellCrash.tar.gz}"
say "执行 init.sh（CRASHDIR=$CD, 更新源=$BASE_URL）"
CRASHDIR="$CD" my_alias=crash url="$BASE_URL" sh /tmp/SC_tmp/init.sh </dev/null >/tmp/sc_install/init.log 2>&1 || die "init.sh 失败，日志: $(tail -3 /tmp/sc_install/init.log)"
say "init.sh 完成: $(tail -1 /tmp/sc_install/init.log)"
[ -f "$CD/configs/ShellCrash.cfg" ] || die "安装后没找到 $CD/configs/ShellCrash.cfg"
export CRASHDIR="$CD"
. "$CD/libs/set_config.sh"
[ -n "$(cat "$CD/version" 2>/dev/null)" ] && setconfig versionsh_l "$(cat "$CD/version")"   # 重复安装时 init.sh 会把它清空

# ------------------------------------------------------------------ 2. 内核（按 ShellCrash 自己的规则判断 CPU 架构）
. "$CD/libs/check_cpucore.sh" 2>/dev/null
check_cpucore 2>/dev/null
[ -n "${cpucore:-}" ] || die "无法识别 CPU 架构（uname -m = $(uname -m)），请进 crash 菜单手动下载内核"
say "CPU 架构: $(uname -m) -> cpucore=$cpucore"
urls_core=""; for m in $MIRRORS_BIN; do urls_core="$urls_core $m/bin/meta/clash-linux-$cpucore.tar.gz"; done
if [ ! -s "$CD/CrashCore.tar.gz" ] && [ ! -s "$CD/CrashCore.gz" ]; then
    dl_any "$WORK/CrashCore.tar.gz" $urls_core || die "mihomo 内核下载失败，请进 crash 菜单手动下载"
    tar -tzf "$WORK/CrashCore.tar.gz" >/dev/null 2>&1 || die "内核包损坏"
    mv -f "$WORK/CrashCore.tar.gz" "$CD/CrashCore.tar.gz" && chmod 644 "$CD/CrashCore.tar.gz"
fi
say "内核: $(ls -l "$CD"/CrashCore.* 2>/dev/null | awk '{print $5, $9}' | head -1)"

# ------------------------------------------------------------------ 3. GeoData / 面板（可失败）
urls_mmdb=""; urls_geo=""; urls_db=""
for m in $MIRRORS_BIN; do urls_mmdb="$urls_mmdb $m/bin/geodata/cn_mini.mmdb"; urls_geo="$urls_geo $m/bin/geodata/geosite.dat"; urls_db="$urls_db $m/bin/dashboard/zashboard.tar.gz"; done
[ -s "$CD/Country.mmdb" ] || dl_any "$CD/Country.mmdb" $urls_mmdb || say "GeoIP 下载失败（首次启动时 ShellCrash 会再试）"
[ -s "$CD/GeoSite.dat" ] || dl_any "$CD/GeoSite.dat" $urls_geo || say "GeoSite 下载失败（首次启动时 ShellCrash 会再试）"
LAN_IP=$(uci -q get network.lan.ipaddr 2>/dev/null || echo 192.168.31.1)
if [ ! -f "$CD/ui/index.html" ]; then
    if dl_any "$WORK/zashboard.tar.gz" $urls_db; then
        rm -rf "$CD/ui" && mkdir -p "$CD/ui" && tar -zxf "$WORK/zashboard.tar.gz" -C "$CD/ui" \
        && sed -i "s/127\.0\.0\.1/$LAN_IP/g" "$CD"/ui/assets/*.js 2>/dev/null \
        && sed -i "s/9090/9999/g" "$CD"/ui/assets/*.js 2>/dev/null
        say "面板: zashboard 已安装到 $CD/ui"
    else
        say "面板下载失败（不影响代理功能，可稍后在 crash 菜单 9 里安装）"
    fi
fi

# ------------------------------------------------------------------ 4. 配置
. "$CD/libs/set_config.sh"
setconfig crashcore meta
setconfig cpucore "$cpucore"
setconfig redir_mod 'Redir模式'
setconfig dns_mod 'redir_host'
setconfig firewall_area '1'
setconfig firewall_mod 'iptables'
setconfig cn_ip_route 'OFF'
setconfig ipv6_redir 'OFF'
setconfig disoverride '0'
[ -n "$PANEL_SECRET" ] && setconfig secret "$PANEL_SECRET"
say "配置: $(grep -vE '^(Url|Https|secret|token)=' "$CD/configs/ShellCrash.cfg" | tr '\n' ' ')"

# ------------------------------------------------------------------ 5. 订阅
if [ "$SUB_URL" != "-" ]; then
    say "下载订阅到 yamls/config.yaml ..."
    if ! dl "$SUB_URL" "$WORK/config.yaml"; then
        # 下载失败时把服务器返回的状态码和正文开头带出来，方便判断是订阅本身的问题还是网络问题
        _code=$(curl -ksSL -m 30 -o "$WORK/sub_err.txt" -w '%{http_code}' "$SUB_URL" 2>/dev/null)
        die "订阅下载失败（HTTP ${_code:-000}）：$(head -c 200 "$WORK/sub_err.txt" 2>/dev/null | tr '\n' ' ') —— 订阅地址是否有效/已过期？也可稍后在路由器上执行 crash 命令手动导入"
    fi
    grep -qE '^(proxies|proxy-groups|proxy-providers):' "$WORK/config.yaml" || die "订阅内容不像 Clash 配置（没有 proxies/proxy-groups）"
    mv -f "$WORK/config.yaml" "$CD/yamls/config.yaml"
    chmod 600 "$CD/yamls/config.yaml"
    # 完整配置链接存到 Https=（Url= 留空）：ShellCrash 菜单里的"更新订阅"和 sub_refresh.sh 都会直接用它，
    # 不会被 ShellCrash 再套一层自己的订阅转换
    setconfig Https "$SUB_URL"
    setconfig Url ''
    say "订阅已导入: $(wc -c < "$CD/yamls/config.yaml") 字节，节点数约 $(grep -c '^ *- *{\?name:\|^ *- *name:' "$CD/yamls/config.yaml")"
else
    if [ ! -s "$CD/yamls/config.yaml" ]; then
        # 没有配置时内核不会启动，先放一个“全部直连”的占位配置；导入订阅后会被替换
        printf '%s\n' '# 占位配置：全部直连。导入订阅后会替换：重新运行 install_shellcrash.sh 带订阅地址，或在路由器上执行 crash 菜单导入' \
            'mode: rule' 'proxies: []' 'proxy-groups: []' 'rules:' '  - MATCH,DIRECT' > "$CD/yamls/config.yaml"
        say "未导入订阅：已写入“全部直连”的占位配置。之后导入订阅：重新运行本脚本并带上订阅地址，或在路由器上执行 crash 菜单"
    else
        say "未导入订阅：沿用已有配置 $CD/yamls/config.yaml"
    fi
fi

# ------------------------------------------------------------------ 6. 恢复 SSH 固化 include（init.sh 会删掉 firewall.auto_ssh）
if [ -f /data/auto_ssh/auto_ssh.sh ]; then
    uci -q set firewall.auto_ssh=include
    uci set firewall.auto_ssh.type='script'
    uci set firewall.auto_ssh.path='/data/auto_ssh/auto_ssh.sh'
    uci set firewall.auto_ssh.enabled='1'
    uci commit firewall
    say "已恢复 SSH 固化 include (firewall.auto_ssh)"
fi
say "开机自启: $(uci -q get firewall.ShellCrash.path) / $(ls /etc/init.d/shellcrash 2>/dev/null)"

# ------------------------------------------------------------------ 6b. 订阅自愈（router.py --with router/sub_refresh.sh:/tmp/sub_refresh.sh）
if [ -s /tmp/sub_refresh.sh ] && command -v crontab >/dev/null 2>&1; then
    mkdir -p "$CD/task" && sed 's/\r$//' /tmp/sub_refresh.sh > "$CD/task/sub_refresh.sh" && chmod +x "$CD/task/sub_refresh.sh" && rm -f /tmp/sub_refresh.sh
    crontab -l 2>/dev/null | grep -v 'ShellCrash/task/sub_refresh.sh' > /tmp/sc_cron.tmp
    echo "*/10 * * * * /bin/sh $CD/task/sub_refresh.sh check >/dev/null 2>&1" >> /tmp/sc_cron.tmp
    if crontab /tmp/sc_cron.tmp; then
        say "已启用订阅自愈: 代理连续 30 分钟不通 → 自动刷新订阅并重启（日志 /tmp/ShellCrash/sub_refresh.log，手动: sh $CD/task/sub_refresh.sh status|force）"
    else
        say "注意: 写入 crontab 失败，订阅自愈未启用"
    fi
    rm -f /tmp/sc_cron.tmp
fi

# ------------------------------------------------------------------ 7. 启动 + 自检
"$CD/start.sh" stop >/dev/null 2>&1
/etc/init.d/shellcrash start >/dev/null 2>&1 || "$CD/start.sh" start >/dev/null 2>&1
n=0
while [ $n -lt 60 ] && [ -z "$(pidof CrashCore)" ]; do sleep 2; n=$((n+2)); done
[ -n "$(pidof CrashCore)" ] || die "CrashCore 没有启动。查看日志: tail -50 /tmp/ShellCrash/ShellCrash.log ; 配置校验: cat /tmp/ShellCrash/error.yaml"
say "CrashCore 已运行 (pid $(pidof CrashCore | tr '\n' ' '))，用时约 ${n}s"
n=0   # 内核起来后 ShellCrash 还要装 iptables 透明代理规则，等它一下
while [ $n -lt 30 ] && [ "$(iptables -t nat -S 2>/dev/null | grep -c shellcrash)" = "0" ]; do sleep 3; n=$((n+3)); done
rules=$(iptables -t nat -S 2>/dev/null | grep -c shellcrash)
if [ "$rules" = "0" ]; then
    say "注意: 没有看到 iptables 透明代理规则（代理尚未生效）。看日志: tail -50 /tmp/ShellCrash/ShellCrash.log"
else
    say "iptables 透明代理规则: $rules 条（局域网设备无需任何设置即可走代理）"
fi
say "版本: $(curl -s -m 5 http://127.0.0.1:9999/version 2>/dev/null || wget -q -T 5 -O - http://127.0.0.1:9999/version 2>/dev/null)"
[ -s /tmp/ShellCrash/error.yaml ] && say "警告: 存在 /tmp/ShellCrash/error.yaml（配置有错误，已退回基础配置）"
rm -rf "$WORK" /tmp/SC_tmp
say "面板地址: http://$LAN_IP:9999/ui/    代理端口: mixed 7890 / redir 7892"
say "INSTALL_DONE"
exit 0
