#!/bin/sh
# ============================================================
#  campus-auth.sh — Dr.COM ePortal 自动认证 + 无线链路自愈
#
#  【原理】
#    1. Dr.COM 把每个参数值做 hex(明文 XOR 0x24) 编码
#    2. 整条请求里只有 wlan_user_ip 会变（DHCP 换 IP）
#    3. 掉线后无线可能"僵尸关联"（有 IP、有信号，但数据面已死）
#       此时必须先 ifdown/ifup WAN 接口，否则认证请求发不出去
#
#  【用法】
#    sh campus-auth.sh                     正常跑（在线跳过 / 掉线自愈）
#    sh campus-auth.sh force               跳过在线检查，强制认证一次
#    sh campus-auth.sh bounce              只重启 WAN，不做认证（排障）
#    sh campus-auth.sh encode 10.0.0.26    打印编码结果（自检）
#
#  【日志】logread -e campus-auth   或   cat /tmp/campus-auth.log
# ============================================================

# ------------------------------------------------------------
#  1. 抓包参数  ★★★ 必须替换 ★★★
#     浏览器 F12 -> Network -> 找 /eportal/portal/login -> Copy as cURL
#     把 URL 里的每个参数值原样粘进来（已是 hex 编码，不要再解码）
# ------------------------------------------------------------
CALLBACK='405615141417'          # = hex("dr1003")
USER_ACCOUNT='REPLACE_ME'        # ★ 你的账号编码值
USER_PASSWORD='REPLACE_ME'       # ★ 你的密码编码值（密文，不要改）
USER_MAC='141414141414141414141414'   # 通常是全 0，照抄
VLAN_ID='14'
AC_IP='REPLACE_ME'               # ★ 认证设备 IP 的编码值
AC_NAME='REPLACE_ME'             # ★ 认证设备名的编码值（如 ME60）
JS_VERSION='100a110a15'          # ★ 照抄
LANG_ENC='5e4c09474a'            # hex("zh-cn")
OPERATE='544b565045487b484b434d4a'    # hex("portal_login")
V='7088'                         # 未编码的版本号，照抄
UA_ENC='REPLACE_ME'              # ★ user_agent 参数的编码值
PROGRAM_INDEX='REPLACE_ME'       # ★ 照抄
PAGE_INDEX='REPLACE_ME'          # ★ 照抄

# ------------------------------------------------------------
#  2. 网络配置
# ------------------------------------------------------------
WAN_IF='phy0-sta0'          # 拿到校园网 IP 的物理网卡（ip addr 查看）
WAN_LOGICAL='wwan'          # LuCI 里的逻辑接口名（ifdown/ifup 用这个）
PORTAL_HOST='wifi.example.edu.cn'    # ★ 认证服务器域名
PORTAL_PORT='804'                    # ★ 端口
PORTAL_IP='10.0.0.1'                 # ★ 门户 IP（写死可摆脱 DNS 依赖）

BOUNCE_GAP=600              # 两次重启 WAN 的最小间隔（秒），防抖

# ------------------------------------------------------------
#  3. 其它
# ------------------------------------------------------------
CHECK_URLS='http://connect.rom.miui.com/generate_204 http://www.gstatic.com/generate_204'
LOGFILE='/tmp/campus-auth.log'
RESPFILE='/tmp/campus-auth.resp'
LOCK='/tmp/campus-auth.lock'
BOUNCE_STAMP='/tmp/campus-auth.bounce'

# ============================================================
#  以下一般不需要改
# ============================================================

QS="callback=${CALLBACK}&login_method=15&is_base64encode=15&\
user_account=${USER_ACCOUNT}&user_password=${USER_PASSWORD}&\
wlan_user_ip={{IPHEX}}&wlan_user_ipv6=&wlan_user_mac=${USER_MAC}&\
wlan_vlan_id=${VLAN_ID}&wlan_ac_ip=${AC_IP}&wlan_ac_name=${AC_NAME}&\
authex_enable=&jsVersion=${JS_VERSION}&uuid=&terminal_type=15&\
lang=${LANG_ENC}&user_agent=${UA_ENC}&enable_r3=14&mac_type=14&rcn=&\
operate=${OPERATE}&business_type=15&program_index=${PROGRAM_INDEX}&\
page_index=${PAGE_INDEX}&encrypt=1&v=${V}&lang=zh"

log() {
    logger -t campus-auth "$*" 2>/dev/null
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$LOGFILE"
}

get_ip() {
    ip addr show dev "$WAN_IF" 2>/dev/null \
        | awk '/inet /{sub(/\/.*/,"",$2); print $2; exit}'
}

get_gw() {
    ip route show default 2>/dev/null | awk '/default/{print $3; exit}'
}

# hex(每个字节 XOR 0x24) —— Dr.COM 的参数编码
hex_encode() {
    _in="$1"; _out=''
    while [ -n "$_in" ]; do
        _ch=${_in%"${_in#?}"}; _in=${_in#?}
        _code=$(printf '%d' "'$_ch" 2>/dev/null) || return 1
        _out="${_out}$(printf '%02x' $((_code ^ 36)))"
    done
    printf '%s' "$_out"
}

is_online() {
    for _u in $CHECK_URLS; do
        _c=$(curl -s -m 6 -o /dev/null -w '%{http_code}' "$_u" 2>/dev/null)
        [ "$_c" = "204" ] && return 0
    done
    return 1
}

# 门户是否可达 —— 判断"链路是否活着"最直接的依据
portal_ok() {
    _c=$(curl -s -m 6 -o /dev/null -w '%{http_code}' "http://${PORTAL_IP}/" 2>/dev/null)
    [ -n "$_c" ] && [ "$_c" != "000" ] && return 0
    return 1
}

# 重启 WAN，救回僵尸关联
bounce_wan() {
    _now=$(date +%s)
    _last=0
    [ -f "$BOUNCE_STAMP" ] && _last=$(cat "$BOUNCE_STAMP" 2>/dev/null)
    case "$_last" in ''|*[!0-9]*) _last=0 ;; esac
    if [ $((_now - _last)) -lt "$BOUNCE_GAP" ]; then
        log "距上次重启 WAN 仅 $((_now - _last))s（限 ${BOUNCE_GAP}s），本轮跳过"
        return 1
    fi
    echo "$_now" >"$BOUNCE_STAMP"

    log "WAN 链路假死（门户 ${PORTAL_IP} 不可达），重启 ${WAN_LOGICAL}"
    ifdown "$WAN_LOGICAL" 2>/dev/null
    sleep 3
    ifup "$WAN_LOGICAL" 2>/dev/null

    _i=0
    while [ $_i -lt 20 ]; do
        sleep 2
        [ -n "$(get_ip)" ] && break
        _i=$((_i + 1))
    done
    log "重启完成，IP=$(get_ip)  网关=$(get_gw)"
    return 0
}

do_login() {
    IP=$(get_ip)
    if [ -z "$IP" ]; then
        log "没有 WAN IP，无法认证"
        return 1
    fi
    IPHEX=$(hex_encode "$IP") || { log "IP 编码失败($IP)"; return 1; }
    _q=$(printf '%s' "$QS" | sed "s/{{IPHEX}}/${IPHEX}/")
    _url="https://${PORTAL_HOST}:${PORTAL_PORT}/eportal/portal/login?${_q}"

    # 用 --resolve 写死 IP，摆脱 DNS 依赖；失败再退回普通解析
    _meta=$(curl -k -sS -m 15 -o "$RESPFILE" \
        -w 'code=%{http_code} ip=%{remote_ip} t=%{time_total}' \
        --resolve "${PORTAL_HOST}:${PORTAL_PORT}:${PORTAL_IP}" \
        --url "$_url" \
        -H 'accept: */*' \
        -H "referer: https://${PORTAL_HOST}/" 2>&1)

    case "$_meta" in
        *code=000*)
            log "带 --resolve 连接失败[$_meta]，改用 DNS 重试"
            _meta=$(curl -k -sS -m 15 -o "$RESPFILE" \
                -w 'code=%{http_code} ip=%{remote_ip} t=%{time_total}' \
                --url "$_url" \
                -H 'accept: */*' \
                -H "referer: https://${PORTAL_HOST}/" 2>&1)
            ;;
    esac

    _body=$(tr -d '\r\n' <"$RESPFILE" 2>/dev/null | cut -c1-400)
    log "HTTP[$_meta]"
    log "BODY[$_body]"

    case "$_body" in
        *'"result":1'*)              log "认证成功"; return 0 ;;
        *已在线*|*已经在线*|*已登录*) log "账号已在线"; return 0 ;;
        *'"result":0'*)              log "认证被拒绝"; return 2 ;;
    esac
    log "响应无法识别"
    return 2
}

# ---------------- 子命令 ----------------
case "$1" in
    encode) hex_encode "$2"; echo; exit 0 ;;
    bounce) bounce_wan; exit $? ;;
esac

# ---------------- 单实例锁 ----------------
if ! mkdir "$LOCK" 2>/dev/null; then
    _old=$(cat "$LOCK/pid" 2>/dev/null)
    if [ -n "$_old" ] && kill -0 "$_old" 2>/dev/null; then exit 0; fi
    rm -rf "$LOCK"
    mkdir "$LOCK" 2>/dev/null || exit 0
fi
echo $$ >"$LOCK/pid"
trap 'rm -rf "$LOCK"' EXIT INT TERM

# ---------------- 主流程 ----------------
command -v curl >/dev/null 2>&1 || {
    log "缺少 curl，请执行: opkg update && opkg install curl"
    exit 1
}

if [ "$1" != "force" ] && is_online; then
    exit 0
fi

log "检测到离线，开始自愈流程"

# 第 1 步：链路健康检查
if portal_ok; then
    log "门户可达，链路正常 → 直接认证"
else
    log "门户 ${PORTAL_IP} 不可达 → 判定链路假死"
    bounce_wan
fi

# 第 2 步：认证（最多 2 轮）
_n=0
_rc=2
while [ $_n -lt 2 ]; do
    do_login
    _rc=$?
    [ $_rc -eq 0 ] && break
    _n=$((_n + 1))
    [ $_n -lt 2 ] && { log "10 秒后重试"; sleep 10; }
done

# 第 3 步：复检
sleep 3
if is_online; then
    log "复检：网络已通"
else
    log "复检：仍未通（返回码 $_rc）"
fi

exit 0
