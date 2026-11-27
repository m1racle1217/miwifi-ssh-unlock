#!/bin/sh
# ota_off.sh — 关闭小米路由器的固件自动升级（官方开关 + 定时任务双保险，重启后仍有效）。
#
# 为什么：固件一升级，SSH 漏洞和 ShellCrash 基本都会失效，而且新固件往往不可降级。
# 原理：官方 App 里的“自动升级”开关就是 uci otapred.settings.auto；另外固件自带
# cron 任务 /usr/sbin/otapredownload 会在凌晨检查并自动刷机，这里把它注释掉。
#
# 用法：python router.py --script router/ota_off.sh            # 关闭（默认）
#       python router.py --script router/ota_off.sh -- status  # 查看
#       python router.py --script router/ota_off.sh -- on      # 恢复官方行为
set -u
say() { echo "[ota] $*"; }
MODE="${1:-off}"
CRON=/etc/crontabs/root

status() {
    say "otapred.settings.auto = $(uci -q get otapred.settings.auto || echo '(无此配置)')"
    if [ -f "$CRON" ]; then
        if grep -q '^#NOOTA' "$CRON"; then say "cron otapredownload: 已禁用"; else say "cron otapredownload: 启用"; fi
    fi
}

case "$MODE" in
    status)
        status
        ;;
    off|on)
        if [ "$MODE" = off ]; then VAL=0; else VAL=1; fi
        if uci -q get otapred.settings.auto >/dev/null 2>&1 || [ -f /etc/config/otapred ]; then
            uci set otapred.settings.auto=$VAL && uci commit otapred
            say "otapred.settings.auto -> $VAL"
        else
            say "本机没有 otapred 配置（非小米官方固件？），只处理 cron"
        fi
        if [ "$MODE" = off ]; then
            # 只注释尚未被注释的 otapredownload 行；备份原文件
            cp -f "$CRON" "$CRON.otabak" 2>/dev/null
            sed -i '/^[^#].*otapredownload/s/^/#NOOTA /' "$CRON"
        else
            sed -i 's/^#NOOTA //' "$CRON"
        fi
        if pidof crond >/dev/null 2>&1; then /etc/init.d/cron restart >/dev/null 2>&1; fi
        sleep 1
        status
        say "持久化位置: $(readlink -f "$CRON" 2>/dev/null || echo "$CRON")"
        ;;
    *)
        echo "用法: ota_off.sh [off|on|status]"; exit 1
        ;;
esac
say "OTA_DONE"
exit 0
