#!/bin/sh
# sub_refresh.sh - 订阅自动刷新 + 代理断线自愈（由 install_shellcrash.sh 部署到 <安装目录>/task/，由 cron 每 10 分钟调用）
#
# 背景：机场会不定期更换节点域名，路由器上保存的旧订阅会整体失效（所有代理连接
#       "dns resolve failed"），而 ShellCrash 本身不会自动重新拉订阅。
#
# 用法：sub_refresh.sh check   # cron 调用：代理连续 3 次(约 30 分钟)不通 → 重新拉订阅，内容有变才重启
#       sub_refresh.sh force   # 手动：立刻拉一次订阅，内容有变则重启
#       sub_refresh.sh status  # 查看状态与最近日志
#
# 退出码：0 正常/已更新  1 下载失败或订阅无效  2 订阅无变化  3 没配置订阅链接
CD=/data/other/ShellCrash
[ -f "$CD/configs/ShellCrash.cfg" ] || CD=$(dirname "$(dirname "$(readlink -f "$0")")")
CFG=$CD/configs/ShellCrash.cfg
CUR=$CD/yamls/config.yaml
TMP=/tmp/ShellCrash
STATE=$TMP/sub_watch.state     # 连续失败计数（内存盘，重启清零）
LASTF=$TMP/sub_refresh.last    # 上次自动刷新时间（6 小时内不重复）
LOG=$TMP/sub_refresh.log

log() {
    echo "$(date '+%F %T') $*" >> "$LOG"
    [ "$(wc -l < "$LOG")" -gt 200 ] && tail -n 100 "$LOG" > "$LOG.t" && mv -f "$LOG.t" "$LOG"
    logger -t ShellCrash "sub_refresh: $*"
}

# 订阅链接存在 ShellCrash.cfg 的 Https=（完整配置链接）或 Url=（原始订阅）里；模板自带空的 Https=，所以要取"非空"的那个
sub_url() {
    for k in Https Url; do
        u=$(grep -E "^$k=" "$CFG" 2>/dev/null | tail -n1 | cut -d= -f2- | tr -d "'\"" | sed 's/\\&/\&/g')
        [ -n "$u" ] && { echo "$u"; return 0; }
    done
    return 1
}

# 下载到 $1；必须是含节点的 Clash 配置才算成功
fetch() {
    u=$(sub_url) || { log "未配置订阅链接(ShellCrash.cfg 里没有 Https=/Url=)"; return 3; }
    if command -v curl >/dev/null 2>&1; then
        curl -s -k -f -m 60 -A 'clash.meta' -o "$1" "$u" 2>/dev/null
    else
        wget -q -T 60 -U 'clash.meta' -O "$1" "$u" 2>/dev/null
    fi
    [ -s "$1" ] && grep -q '^proxies:' "$1" && grep -q -E '^[[:space:]]*-[[:space:]]*\{?[[:space:]]*name:' "$1"
}

# 比较 $1 $2，忽略会随使用量变化的套餐信息行（流量/到期）
same() {
    a=$(grep -v -E 'Traffic|Expire|流量|到期|套餐' "$1" | md5sum)
    b=$(grep -v -E 'Traffic|Expire|流量|到期|套餐' "$2" | md5sum)
    [ "$a" = "$b" ]
}

node_count() { grep -c -E '^[[:space:]]*-[[:space:]]*\{?[[:space:]]*name:' "$1" 2>/dev/null; }

refresh() {
    NEW=$TMP/config_new.yaml
    fetch "$NEW"; rc=$?
    [ $rc -eq 0 ] || { rm -f "$NEW"; log "订阅下载失败或内容无效"; return 1; }
    if [ -s "$CUR" ] && same "$NEW" "$CUR"; then
        rm -f "$NEW"; log "订阅无变化($(node_count "$CUR") 节点)"; return 2
    fi
    [ -s "$CUR" ] && cp -f "$CUR" "$CUR.bak"
    mv -f "$NEW" "$CUR"; chmod 600 "$CUR"
    log "订阅已更新：$(node_count "$CUR") 节点，重启 ShellCrash"
    "$CD/start.sh" restart >/dev/null 2>&1
    log "重启完成 CrashCore pid=$(pidof CrashCore)"
    return 0
}

# 走代理端口访问 gstatic，检验"规则分流 → 节点"整条链路是否通
alive() {
    curl -s -o /dev/null -m 8 -x http://127.0.0.1:7890 -w '%{http_code}' https://www.gstatic.com/generate_204 2>/dev/null | grep -q '^204$'
}

case "$1" in
    force)
        refresh; rc=$?
        echo "refresh exit=$rc"; tail -n 3 "$LOG" 2>/dev/null
        exit $rc ;;
    status)
        echo "CrashCore pid: $(pidof CrashCore)"
        printf 'proxy alive: '; alive && echo yes || echo NO
        echo "fail counter: $(cat "$STATE" 2>/dev/null || echo 0)"
        [ -f "$LASTF" ] && echo "last auto refresh: $(date -d @"$(cat "$LASTF")" '+%F %T' 2>/dev/null)"
        echo "cron: $(crontab -l 2>/dev/null | grep sub_refresh)"
        echo "--- log (last 10)"; tail -n 10 "$LOG" 2>/dev/null
        exit 0 ;;
    check|"")
        pidof CrashCore >/dev/null 2>&1 || exit 0          # 内核没跑（关机/重启中）不处理
        mkdir -p "$TMP"
        if alive; then echo 0 > "$STATE"; exit 0; fi
        n=$(cat "$STATE" 2>/dev/null); case "$n" in ''|*[!0-9]*) n=0 ;; esac
        n=$((n + 1)); echo "$n" > "$STATE"
        [ "$n" -lt 3 ] && exit 0                           # 连续 3 次(约 30 分钟)不通才动手
        echo 0 > "$STATE"
        now=$(date +%s); last=$(cat "$LASTF" 2>/dev/null); case "$last" in ''|*[!0-9]*) last=0 ;; esac
        [ $((now - last)) -lt 21600 ] && exit 0            # 6 小时内最多自动刷新一次
        echo "$now" > "$LASTF"
        log "代理连续 $n 次检测不通，尝试刷新订阅"
        refresh
        exit 0 ;;
    *)
        echo "用法: $0 check|force|status" >&2; exit 1 ;;
esac
