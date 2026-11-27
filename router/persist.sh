#!/bin/sh
# persist.sh — 让 SSH 在重启后依旧可用（小米官方固件 /etc 是内存盘，重启即还原）。
#
# 原理：fw3 在每次防火墙启动/重载时会 source uci 里的 include 脚本。我们把一个
# “解除 dropbear 渠道限制 + 重启 dropbear”的脚本放到持久分区，注册为 include，
# 开机时防火墙一起来就自动把 SSH 拉起。幂等，可反复执行。
#
# 用法（在本机仓库目录执行）：python router.py --script router/persist.sh
set -u
say() { echo "[persist] $*"; }
die() { echo "[persist] 错误: $*"; exit 1; }

[ "$(id -u)" = "0" ] || die "需要 root 权限执行"

# 1) nvram 标志（官方固件据此决定是否放行 dropbear）
nvram set ssh_en=1
nvram set telnet_en=1
nvram commit 2>/dev/null
say "nvram ssh_en=$(nvram get ssh_en) telnet_en=$(nvram get telnet_en)"

# 2) 立即解除 dropbear 的 release 渠道限制（本次运行有效）
if [ -f /etc/init.d/dropbear ] && grep -q 'channel=' /etc/init.d/dropbear; then
    sed -i 's/channel=.*/channel="debug"/' /etc/init.d/dropbear
    say "dropbear init: $(grep -n 'channel=' /etc/init.d/dropbear)"
else
    say "未找到 /etc/init.d/dropbear 的 channel 行（非官方固件？跳过）"
fi

# 3) 持久分区：/data 是 ubifs 持久分区（preinit 阶段就已挂载），重启不丢
PERSIST_ROOT=""
for d in /data /userdisk; do
    if [ -d "$d" ] && [ -w "$d" ]; then PERSIST_ROOT="$d"; break; fi
done
[ -n "$PERSIST_ROOT" ] || die "找不到可写的持久分区（/data、/userdisk 都不可写）"
mkdir -p "$PERSIST_ROOT/auto_ssh"

# 3a) 主机密钥持久化。/etc/dropbear 在内存盘里，重启后密钥会重新生成，ssh 客户端就会报
#     "REMOTE HOST IDENTIFICATION HAS CHANGED" 并拒绝连接。把密钥存到持久分区，开机时由 auto_ssh.sh 恢复。
KEYDIR="$PERSIST_ROOT/auto_ssh/keys"
mkdir -p "$KEYDIR" && chmod 700 "$KEYDIR"
[ -s /etc/dropbear/dropbear_rsa_host_key ] || dropbearkey -t rsa -f /etc/dropbear/dropbear_rsa_host_key >/dev/null 2>&1
if ls "$KEYDIR"/*_host_key >/dev/null 2>&1; then
    # 以保存过的为准（保证同一台路由器密钥永远不变）
    for __k in "$KEYDIR"/*_host_key; do cp -f "$__k" "/etc/dropbear/$(basename "$__k")"; done
    say "主机密钥: 沿用已保存的（$KEYDIR），重启后不变"
else
    for __k in /etc/dropbear/*_host_key; do [ -s "$__k" ] && cp "$__k" "$KEYDIR/"; done
    say "主机密钥: 已保存到 $KEYDIR，重启后不变（ssh 客户端不会再报 HOST IDENTIFICATION CHANGED）"
fi
chmod 600 "$KEYDIR"/*_host_key /etc/dropbear/*_host_key 2>/dev/null

# 3b) 开机脚本 + fw3 include
cat > "$PERSIST_ROOT/auto_ssh/auto_ssh.sh" <<'EOF'
#!/bin/sh
# 由 miwifi-ssh-unlock 生成：开机时解除 dropbear 的 release 渠道限制并启动 SSH。
# 注意：fw3 会 source 本文件，里面不要出现 exit，变量名用 __ 前缀避免和 fw3 冲突。
sleep 5
nvram set ssh_en=1
nvram set telnet_en=1
nvram commit 2>/dev/null
# 恢复保存的主机密钥（/etc 是内存盘，不恢复的话每次重启密钥都会变）
if ls @ROOT@/auto_ssh/keys/*_host_key >/dev/null 2>&1; then
    mkdir -p /etc/dropbear
    for __k in @ROOT@/auto_ssh/keys/*_host_key; do
        cp -f "$__k" "/etc/dropbear/$(basename "$__k")" && chmod 600 "/etc/dropbear/$(basename "$__k")"
    done
fi
sed -i 's/channel=.*/channel="debug"/g' /etc/init.d/dropbear 2>/dev/null
/etc/init.d/dropbear enable 2>/dev/null
/etc/init.d/dropbear restart 2>/dev/null
EOF
sed -i "s#@ROOT@#$PERSIST_ROOT#g" "$PERSIST_ROOT/auto_ssh/auto_ssh.sh"
chmod 755 "$PERSIST_ROOT/auto_ssh/auto_ssh.sh"

uci -q set firewall.auto_ssh=include || die "uci 不可用"
uci set firewall.auto_ssh.type='script'
uci set firewall.auto_ssh.path="$PERSIST_ROOT/auto_ssh/auto_ssh.sh"
uci set firewall.auto_ssh.enabled='1'
uci commit firewall
say "fw3 include: $(uci -q get firewall.auto_ssh.path) (enabled=$(uci -q get firewall.auto_ssh.enabled))"

# 4) 开机启动链接 + 立即用 init 脚本重启一次
/etc/init.d/dropbear enable 2>/dev/null
#     （只看主进程：命令行带 -F 的才是 dropbear 主进程，孤儿会话进程不算）
stray=""
for p in $(pidof dropbear 2>/dev/null); do
    if [ "$(awk '/^PPid/{print $2}' /proc/$p/status 2>/dev/null)" = "1" ] && tr '\0' ' ' </proc/$p/cmdline 2>/dev/null | grep -q ' -F ' && ! grep -qx "$p" /var/run/dropbear.*.pid 2>/dev/null; then stray="$stray $p"; fi
done
if [ -n "$stray" ]; then
    # 解锁脚本直接拉起的 dropbear 不归 procd 管，restart 不会动它；不影响使用，重启后由 procd 接管
    say "检测到非 procd 管理的 dropbear (pid:$stray)，本次不重启；重启路由器后会由 procd 接管"
else
    /etc/init.d/dropbear restart 2>/dev/null
    sleep 2
fi
say "dropbear pid: $(pidof dropbear | tr '\n' ' ')"

# 5) 自检：重载防火墙，确认 include 会跑、dropbear 会被拉起（这正是开机时的路径）
before=$(pidof dropbear | tr '\n' ' ')
/etc/init.d/firewall restart >/dev/null 2>&1
sleep 6
after=$(pidof dropbear | tr '\n' ' ')
say "防火墙重载前 dropbear=[$before] 重载后=[$after]"
netstat -ltn 2>/dev/null | grep -q ':22 ' || die "22 端口未监听，自检失败"
if [ "$before" != "$after" ] || [ -z "$before" ]; then
    say "自检通过：include 生效，dropbear 已被重新拉起"
else
    say "注意：dropbear pid 未变化，include 可能未执行；可稍后重启路由器再验证"
fi
say "root 密码存放位置: $(readlink -f /etc/shadow 2>/dev/null || echo /etc/shadow)"
say "主机密钥指纹: $(dropbearkey -y -f /etc/dropbear/dropbear_rsa_host_key 2>/dev/null | grep -i fingerprint | head -n1)"
say "PERSIST_DONE"
exit 0
