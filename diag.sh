#!/bin/sh
# ============================================================
#  diag.sh — 校园网认证故障诊断（不含任何账号信息）
#
#  用法：  sh diag.sh [WAN接口名] [门户IP]
#  默认：  phy0-sta0 / 10.0.0.1
#
#  重点看第 3 节：如果网关 ARP 是 INCOMPLETE / FAILED，
#  说明链路已"假死"，认证必然失败，需要先 ifdown/ifup。
# ============================================================

WAN_IF="${1:-phy0-sta0}"
PORTAL_IP="${2:-10.0.0.1}"

# 自动从默认路由推网关
GW=$(ip route show default 2>/dev/null | awk '/default/{print $3; exit}')

hr() { echo "--------------------------------------------------"; }

echo "================ 1. 基本信息 ================"
date
echo "uptime(s): $(cut -d' ' -f1 /proc/uptime)"
echo -n "WAN_IF=$WAN_IF  IP="; ip -4 addr show dev "$WAN_IF" 2>/dev/null | awk '/inet /{print $2; exit}'
echo "网关: ${GW:-无}"
echo

echo "================ 2. 联网状态 ================"
for u in http://connect.rom.miui.com/generate_204 \
         http://www.gstatic.com/generate_204 \
         "http://${PORTAL_IP}/"; do
    printf '  %-48s ' "$u"
    curl -s -m 8 -o /dev/null -w 'code=%{http_code} t=%{time_total}\n' "$u" 2>&1 | tr -d '\n'
    echo
done
echo

echo "================ 3. 链路健康（关键）================"
if [ -n "$GW" ]; then
    echo -n "  网关 ARP: "
    ip neigh show "$GW" 2>/dev/null
    case "$(ip neigh show "$GW" 2>/dev/null)" in
        *INCOMPLETE*|*FAILED*|"")
            echo "  >>> 异常：网关 ARP 不通，链路假死，需要 ifdown/ifup $WAN_IF"
            ;;
        *lladdr*)
            echo "  >>> 正常：网关 ARP 已解析"
            ;;
    esac
else
    echo "  没有默认路由 —— WAN 未就绪"
fi
echo

echo "================ 4. 无线关联 ================"
if command -v iw >/dev/null 2>&1; then
    iw dev "$WAN_IF" link 2>&1 | head -6
else
    echo "(无 iw 命令)"
fi
echo

echo "================ 5. DNS ================"
grep nameserver /tmp/resolv.conf.d/resolv.conf.auto 2>/dev/null | head -4
nslookup www.baidu.com 2>&1 | tail -4
echo

echo "================ 6. 默认路由 ================"
ip route show default
echo

echo "================ 7. 无线异常日志 ================"
logread 2>/dev/null | grep -iE 'HW problem|rx aggregation|deauth|disassoc' | tail -8
echo "(空 = 无明显异常)"
echo
hr
echo "诊断完成"
