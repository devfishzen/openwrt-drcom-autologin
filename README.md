# 校园网 Dr.COM ePortal 自动认证（OpenWrt / iStoreOS）

在 OpenWrt / iStoreOS 上定时完成 **Dr.COM（哆点）ePortal** 网页认证，让路由器保持在线的同时，
把整条请求里**唯一会变的那个参数**自动替换掉。

这个仓库真正有价值的不是"重放抓包"，而是第 3 节：**掉线后无线链路会假死**，
只重试认证永远救不回来 —— 必须先重启 WAN 接口。

---

## 1. 适用场景

- 校园网是 **Dr.COM 哆点 / ePortal 网页认证**（不是 802.1X，不是锐捷客户端）
- 判断依据：登录请求里出现 `callback=dr1003`、路径 `/eportal/portal/login`、
  参数 `is_base64encode` / `jsVersion` / `wlan_user_ip`
- 路由器用 **无线中继（STA）** 或**有线**接入校园网

如果你学校是华为原生 Portal（`a79.htm` + `/portal/login`）、深澜（Srun）、
锐捷 802.1X，思路类似但参数不同，需要自行抓包替换。

## 2. 原理：参数是 XOR 编码的

Dr.COM 新版本会把**每个参数值**编码一遍，规则非常简单：

```
编码后 = hex( 明文字节 XOR 0x24 )
```

实测对照（可自行验证）：

| 明文 | 编码后 |
|---|---|
| `dr1003` | `405615141417` |
| `192.168.1.26` | `151d160a15121c0a150a1612` |
| `ME60` | `69611214` |
| `zh-cn` | `5e4c09474a` |
| `portal_login` | `544b565045487b484b434d4a` |

**整条请求里只有 `wlan_user_ip` 会变**（DHCP 换 IP），其余参数对同一账号全部固定。
所以脚本只需要：读当前 WAN IP → 重新编码 → 重放整条请求。

> 注意：`user_password` 是**密文**，不是明文 base64。它是客户端用页面里的固定 key
> 加密后 base64 出来的，**没有时间戳也没有 nonce**，因此可以原样重放。
> 不要去"解密"它，直接照抄。

## 3. 关键坑：掉线后无线链路会"假死"

这是本仓库的重点。真实故障表现：

| 现象 | 值 |
|---|---|
| `iw dev wlan0 link` | **Connected**，信号正常 |
| 接口 IP | **还在** |
| `ip neigh` 里的网关 | **INCOMPLETE** |
| 门户地址 | **完全不可达** |
| DHCP | 仍能正常续租 |

也就是说：**控制面全部正常，数据面已经死了**。
此时任何 HTTP 认证请求都发不出去，只会拿到空响应 —— 重试一万次也没用。

诱因通常是无线网卡的 RX 聚合队列卡死（日志里会看到）：

```
phy0-sta0: HW problem - can not stop rx aggregation for xx:xx:xx:xx:xx:xx tid 0..7
```

**解法：先 `ifdown`/`ifup` 重启 WAN 接口，再认证。**

```sh
ifdown wwan; sleep 3; ifup wwan
```

实测重启后 15 秒内恢复：门户立刻 200，认证立刻返回 `result:1`。

## 4. 快速开始

### 4.1 抓包

1. 连上校园网，保持**未认证**状态
2. 浏览器按 `F12` → Network → 勾选 `Preserve log`
3. 输入账号密码点登录
4. 找到 `/eportal/portal/login` 那条请求 → 右键 → **Copy as cURL (bash)**

### 4.2 填配置

打开 `campus-auth.sh`，把抓到的参数填进「1. 抓包参数」区：

```sh
USER_ACCOUNT='...'    # 照抄，含 hex 编码
USER_PASSWORD='...'   # 照抄，密文不要改
```

接口相关：

```sh
WAN_IF='phy0-sta0'        # 拿到校园网 IP 的网卡，ip addr 查看
WAN_LOGICAL='wwan'        # LuCI 里的逻辑接口名
PORTAL_HOST='wifi.example.edu.cn'
PORTAL_PORT='804'
PORTAL_IP='10.0.0.1'      # 门户 IP，写死可摆脱 DNS 依赖
```

### 4.3 部署

```sh
scp campus-auth.sh root@192.168.1.1:/root/
ssh root@192.168.1.1
chmod 700 /root/campus-auth.sh
sh /root/campus-auth.sh encode <你的WAN IP>   # 自检编码是否正确
sh /root/campus-auth.sh force                 # 手动认证一次
```

### 4.4 定时

```sh
crontab -e
*/3 * * * * /root/campus-auth.sh >/dev/null 2>&1
/etc/init.d/cron restart
```

## 5. 工作流程

```
每 3 分钟执行
   │
   ├─ 已在线？ ──是──► 直接退出（0 秒，不打扰）
   │
   └─ 离线
        │
        ├─ 探测门户是否可达
        │     ├─ 可达 ──► 直接认证（只是会话被踢）
        │     └─ 不可达 ► 判定链路假死
        │                  ifdown wwan → ifup wwan → 等 IP
        │
        ├─ 认证（失败 10 秒后重试一次）
        └─ 复检
```

`BOUNCE_GAP` 限制重启频率（默认 600 秒），防止异常时反复掉线。

## 6. 排错

| 现象 | 原因 | 处理 |
|---|---|---|
| 响应为空、几秒就返回 | 链路不通 / DNS 失效 | 看 `diag.sh`，多半是假死，需重启 WAN |
| `code=000` | 连不上服务器 | 用 `--resolve` 写死 IP |
| `"result":0` + `ret_code:2` | 该 IP 已在线 | 正常，无需处理 |
| 认证成功但很快又断 | 被 AC 踢线 | 看日志有没有 `重启 wwan` |
| 提示密码错误 | 密码字段会变 | 重新抓包，或确认是否用了 `--resolve` |

日志：

```sh
logread -e campus-auth
cat /tmp/campus-auth.log
```

## 7. 已知限制

1. 只处理**认证**和**链路假死**，不处理 802.1X。
2. `BOUNCE_GAP` 内最多重启一次 WAN，期间可能多等一个周期。
3. 学校更换门户 IP 后需同步修改 `PORTAL_IP`。
4. 参数是抓包写死的，改密码后必须重新抓包。
5. 部分学校有"多设备检测"，NAT 后多台设备可能被判共享。

## 8. 免责声明

仅供学习与技术交流，请遵守所在学校的网络使用规定。
因使用本脚本产生的一切后果由使用者自行承担。

## License

MIT
