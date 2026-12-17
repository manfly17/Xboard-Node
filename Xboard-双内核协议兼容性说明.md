# Xboard 双内核协议兼容性说明

适用于 **Xboard-Node（xbnode）与 AriNode（ari-node）管理脚本 3.0 修正版**，使用 Xboard 普通节点接口 UniProxy v1。核对日期为 2026-12-18。

| 管理命令 | 脚本 | 本文对照的后端源码 |
|---|---|---|
| `xbnode` | `xboard-node-3.0.sh` | Xboard-Node 1.13 |
| `ari-node` | `AriNode-3.0.sh` | AriNode 20261129-db9e9fe9 |

> **选核速查**　TUIC v5、AnyTLS、Mieru 和 HY1 选择 Sing-box。HY2 在 xbnode 中可选两种内核，在 AriNode 中选择 Sing-box。两套 3.0 向导配置 REALITY 时均使用 VLESS。需要 Trojan + XHTTP 时使用 xbnode 的 Xray。

## 一、入站协议与内核

✓ 表示在下述限制内，管理脚本允许该入站，且所核对的后端有对应处理路径。— 表示该组合不在当前管理脚本的支持范围。表中列出的是**实际运行内核**。自动切换规则见第二节。

| 协议 | xbnode Sing-box | xbnode Xray | AriNode Sing-box | AriNode Xray | 普通 TLS 证书 |
|---|:---:|:---:|:---:|:---:|---|
| VMess | ✓ | ✓ | ✓ | ✓ | `tls=1` 时需要 |
| VLESS | ✓ | ✓ | ✓ | ✓ | `tls=1` 时需要，REALITY 见第三节 |
| Trojan | ✓ | ✓ | ✓ | ✓ | 需要，建议显式设置 `tls=1` |
| Shadowsocks 原生入站 | ✓ | ✓ | ✓ | ✓ | 无需 |
| Hysteria 1（HY1） | ✓ | — | ✓ | — | 需要 |
| Hysteria 2（HY2） | ✓ | ✓ | ✓ | — | 需要 |
| TUIC v5 | ✓ | — | ✓ | — | 需要 |
| AnyTLS | ✓ | — | ✓ | — | 需要 |
| Mieru | ✓ | — | ✓ | — | 无需 |
| SOCKS | ✓ | — | — | — | 仅支持不启用普通 TLS |
| HTTP Proxy | ✓ | — | — | — | `tls=1` 时需要 |
| NaiveProxy | ✓ | — | — | — | `tls=1` 时需要 |

- **协议名称**　建议面板统一返回小写正式名称。xbnode 要求 `protocol` 匹配注册名，例如 `shadowsocks`、`hysteria`、`naive`。AriNode 可在识别时转换 `ss`、`hy2`、`hysteria2`、`v2ray` 等别名。别名不能代替版本字段。
- **Hysteria**　请使用 `protocol=hysteria`，用整数 `version=1` 或 `version=2` 区分版本。HY1 建议两端均配置有效带宽。AriNode 向导强制要求 `up_mbps` 和 `down_mbps` 为正整数，xbnode 向导没有同等的正值检查。xbnode 的 Xray 仅处理 HY2，其构建器未写入 Sing-box 分支使用的 `obfs` 参数。面板启用混淆时应单独验证。
- **TUIC**　按 v5 配置，建议明确返回整数 `version=5`。向导容忍版本缺省或 0，拒绝 v4。
- **Shadowsocks**　两个向导均拒绝启用插件或提供有效的非空插件参数。SS2022 需要 `server_key`。Xboard-Node 的 Xray 构建器注明，SS2022 多用户应选 BLAKE3 AES 系列，ChaCha20 变体仅适用于单用户。
- **Mieru**　使用自身的 `transport` 选择 TCP 或 UDP。独立 HTTP Proxy 入站与下表中的 HTTP/H2 传输也应分开理解。

## 二、传输与自动选核

下表列出 3.0 向导接受的 `network` 值。建议统一使用小写。未写该字段时，常规组合按 TCP 判断。

| 管理脚本与协议 | Sing-box 直接处理 | Xray 直接处理 |
|---|---|---|
| xbnode · VMess、VLESS、Trojan | `tcp`、`ws`、`grpc`、`httpupgrade`、`http`、`h2` | 左列全部，另含 `xhttp`、`splithttp` |
| AriNode · VMess、VLESS | `tcp`、`ws`、`grpc`、`httpupgrade`、`http`、`h2` | `tcp`、`ws`、`grpc`、`httpupgrade`、`xhttp`、`splithttp` |
| AriNode · Trojan | `tcp`、`ws`、`grpc`、`httpupgrade`、`http`、`h2` | `tcp`、`ws`、`grpc` |

**XHTTP / SplitHTTP 的处理**

| 场景 | 3.0 的实际选择 |
|---|---|
| xbnode 的 VMess、VLESS、Trojan | 统一选用 Xray。若同批节点最终使用不同内核，向导按节点生成独立实例 |
| AriNode 的 VMess、VLESS，选择未命名的 Sing-box | 自动转到 Xray |
| AriNode 的 VMess、VLESS，`CoreName` 指向 Sing-box | 拒绝自动切换，须改选 Xray |
| AriNode 的 VMess、VLESS，已选择 Xray | 直接使用 Xray，正确指向 Xray 的命名内核也可使用 |
| AriNode 的 Trojan | 两种内核均拒绝 XHTTP / SplitHTTP |

xbnode 对这三个协议共用一套按内核区分的传输白名单。AriNode 还会对 Xray 的 Trojan 单独收窄范围。自动切换只适用于列明的场景，例如先选 Xray 再添加 TUIC 时，不能依赖脚本自动改用 Sing-box。

## 三、TLS、REALITY 与证书

### 3.1 面板字段

常规节点接口使用顶层整数 `tls`。请勿用 `security` 或嵌套的名称字段代替这个开关。

| 协议 | `tls=0` | `tls=1` | `tls=2` |
|---|---|---|---|
| VMess | 不使用普通 TLS | 需要证书 | 两套向导均拒绝 |
| VLESS | 不使用普通 TLS | 需要证书 | 两套向导均按 REALITY 校验，无需普通证书 |
| Trojan | xbnode 仍要求证书，AriNode 拒绝 | 需要证书 | 两套向导均拒绝 |

**两套 3.0 向导均只允许 VLESS 使用 REALITY。** 这是管理脚本对当前面板组合的限制。不能据此推断所有版本的独立内核都只支持这一种组合。XHTTP 是传输方式，切换到 Xray 后仍需通过上述 TLS 校验。

HY1、HY2、TUIC 和 AnyTLS 自身需要 TLS。即使普通节点响应没有单列 `tls=1`，也要准备可用证书。

### 3.2 VLESS REALITY 的差异

- 两端都应提供有效的 `tls_settings.server_name` 和 `private_key`。缺少必要参数时向导会停止，普通证书不能填补缺失的 REALITY 参数。
- AriNode 要求明确提供 `tls_settings.server_port`。短 ID 使用字符串，可为空，非空时使用不超过 16 位的偶数长度十六进制。
- xbnode 可接受字符串或非空列表形式的 `short_id`。使用 Xray 时，未指定 `dest` 默认使用 `server_name` 的 443 端口。目标采用其他端口时须明确填写含端口的 `dest`。
- 顶层 `server_port` 是本机节点的监听端口，`tls_settings.server_port` 是 REALITY 握手目标端口。两者用途不同。

### 3.3 证书来源和域名

1. 先判断是否需要普通证书，再检查面板 `cert_config`。xbnode 在需要证书时优先采用有效面板配置，遇到不支持的模式会报错。AriNode 收到 `cert_mode=auto` 时继续检查本地证书配置。
2. 向导优先读取当前节点的 SNI，再参考这个节点返回的有效域名。公开 Xboard 源码的 Hysteria 分支还会返回 `host`，TUIC 分支主要提供 `server_name` 和 `tls_settings`。如果 TUIC 显示“必填”，应核对该节点的 TLS 名称，或手动填写客户端实际校验的域名。空回车可原地重填。
3. 本地向导提供 HTTP-01、DNS-01、已有证书和受条件限制的自签方式。HTTP-01 要求公网 TCP 80 可达。通配符证书应使用 DNS-01，向导可选 Cloudflare 或 AliDNS。VMess 请使用客户端信任的证书，两套向导均拒绝为它新建自签证书。
4. 使用已有证书时核对私钥、有效期及名称覆盖范围。更换域名后重新核验实际加载的证书。未取得校验名称时，脚本无法单独证明该证书可被客户端接受。
5. 自定义 DNS 用于节点解析，DNS-01 用于证明域名控制权。新装默认启用自定义 DNS，默认地址为 `1.1.1.1`。修改该地址不会替面板填写 SNI，也不会为 DNS-01 提供授权。

## 四、同机使用相同端口号

向导重新生成配置时，会比较本轮节点的监听地址、TCP/UDP 及顶层 `server_port`。以下示例假设各节点使用相同监听地址。

| 节点组合 | 预检结果 | 原因 |
|---|---|---|
| VLESS TCP 8443 与 TUIC 8443 | 通过 | 前者监听 TCP，后者监听 UDP |
| Shadowsocks 8443 与 TUIC 8443 | 冲突 | 原生 Shadowsocks 同时监听 TCP 和 UDP，二者都要用 UDP 8443 |
| HY2 8443 与 TUIC 8443 | 冲突 | 二者都要用 UDP 8443 |
| Trojan TCP 8443 与 VLESS TCP 8443 | 冲突 | 二者都要用 TCP 8443 |

冲突时请在 Xboard 修改其中一个节点的**服务端口**，并核对防火墙、端口映射及客户端订阅。预检仅覆盖本轮获取的节点配置。保留原配置安装时不会强制重查全部节点，其他进程占用、端口跳跃和面板后续变更仍需检查实际监听状态。

## 五、核对依据和验证范围

| 核对项 | 源码位置 |
|---|---|
| xbnode 的协议、切核、传输与证书 | `xboard-node-3.0.sh` 第 1800–1819、2002–2123、2383–2445 行 |
| AriNode 的协议、命名内核、传输与证书 | `AriNode-3.0.sh` 第 642–653、663–839、960–984 行 |
| Xboard-Node 1.13 | `internal/kernel/singbox/` 和 `internal/kernel/xray/` 下的 `Protocols()`、`config.go`，以及 `internal/service/service.go` |
| AriNode 20261129-db9e9fe9 | `api/panel/node.go`、`core/selector.go`、`core/sing/node.go`、`core/xray/inbound.go` |
| Xboard 普通节点字段示例 | [ServerService.php 中的 Hysteria 和 TUIC 返回字段](https://github.com/cedar2025/Xboard/blob/master/app/Services/ServerService.php#L1545-L1599) |

本文核对了脚本判断逻辑与后端构建路径。表中未承诺所有客户端、传输参数、在线签发续期和真实连接均已实测。AriNode 安装时获取最新正式版，xbnode 使用 `latest` 镜像。部署时应确认实际后端版本，升级后重新核验关键组合。
