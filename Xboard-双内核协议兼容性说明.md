# Xboard 双内核协议兼容性说明

**适用对象：** `xbnode`、`AriNode` 2.3 管理脚本  
**内核：** Sing-box、Xray

本文档区分三个层次：

1. **协议支持**：对应后端是否注册并实现该协议入站。
2. **内核支持**：指定 Sing-box / Xray 内核是否实际支持该协议。
3. **传输支持**：指定协议与内核组合是否支持对应传输方式。

> 说明：管理脚本中的协议白名单、自动切核规则与后端的实际入站实现必须同时满足。仅有配置构建函数，不代表协议已经注册；仅有内核能力，也不代表后端已接入。

## 状态图例

| 标识 | 含义 |
|:---:|---|
| ✓ | 后端及管理脚本支持 |
| ✗ | 不支持，或管理脚本明确拒绝 |
| → | 管理脚本按规则自动切换内核 |
| 条件支持 | 只有满足表格注明的条件才可使用 |
| 未单独校验 | 脚本没有独立的传输白名单；须以对应后端构建器及运行结果为准 |

---

## 一、协议支持总览

### 1.1 常规代理协议

| 代理协议 | xbnode / Sing-box | xbnode / Xray | AriNode / Sing-box | AriNode / Xray |
|---|:---:|:---:|:---:|:---:|
| VMess | ✓ | ✓ | ✓ | ✓ |
| VLESS | ✓ | ✓ | ✓ | ✓ |
| Trojan | ✓ | ✓ | ✓ | ✓ |
| Shadowsocks（原生入站） | ✓ | ✓ | ✓ | ✓ |
| SOCKS | ✓ | ✗ | ✗ | ✗ |
| HTTP Proxy | ✓ | ✗ | ✗ | ✗ |
| NaiveProxy | ✓ | ✗ | ✗ | ✗ |

### 1.2 特殊代理协议

| 代理协议 | xbnode / Sing-box | xbnode / Xray | AriNode / Sing-box | AriNode / Xray |
|---|:---:|:---:|:---:|:---:|
| Hysteria 1 | ✓ | ✗ | ✓ | ✗ |
| Hysteria 2 | ✓ | ✓ | ✓ | ✗ |
| TUIC v5 | ✓ | ✗ | ✓ | ✗ |
| AnyTLS | ✓ | ✗ | ✓ | ✗ |
| Mieru | ✓ | ✗ | ✓ | ✗ |

**注意：**

- Xboard-Node 的协议标识使用 `hysteria`，通过 `version` 区分 Hysteria 1 / 2；不要把 `hysteria2` 当作独立协议行重复统计。
- xbnode 的 Xray 入站注册了 `hysteria`，但证书判断及实际配置要求版本为 HY2；HY1 不应分配给 Xray。
- AriNode 的 Xray 入站范围为 VMess、VLESS、Trojan、Shadowsocks；Hysteria、TUIC、AnyTLS、Mieru 均应使用 Sing-box。
- AriNode 不提供 NaiveProxy、SOCKS、HTTP Proxy 入站。
- Shadowsocks 插件模式不等同于原生 Shadowsocks 入站。两套脚本对插件配置有额外限制；本表的 ✓ 仅表示原生入站，不代表任意 SIP003 插件组合均可用。

---

## 二、传输方式兼容性

传输方式必须与代理协议、实际运行内核一起判断。下表中 TCP、WS、gRPC 等缩写分别表示 TCP、WebSocket、gRPC。

### 2.1 AriNode：脚本明确校验的组合

AriNode 2.3 管理脚本对下列组合设置了明确的传输白名单：

| 协议 | Sing-box | Xray |
|---|---|---|
| VMess | TCP、WS、gRPC、HTTPUpgrade、HTTP/H2 | TCP、WS、gRPC、HTTPUpgrade、XHTTP、SplitHTTP |
| VLESS | TCP、WS、gRPC、HTTPUpgrade、HTTP/H2 | TCP、WS、gRPC、HTTPUpgrade、XHTTP、SplitHTTP |
| Trojan | TCP、WS、gRPC、HTTPUpgrade、HTTP/H2 | TCP、WS、gRPC |

**AriNode 的 XHTTP / SplitHTTP 规则：**

| 场景 | 处理结果 |
|---|---|
| VMess / VLESS + XHTTP / SplitHTTP，当前为未命名 Sing-box Core | → 自动选择 Xray |
| VMess / VLESS + XHTTP / SplitHTTP，节点显式指定 `CoreName` | ✗ 拦截，不自动回退 |
| Trojan + XHTTP / SplitHTTP | ✗ 拦截 |
| Xray Trojan + HTTPUpgrade / HTTP/H2 | ✗ 拦截；仅 TCP、WS、gRPC 在脚本白名单内 |

> AriNode 的自动切换不是 Sing-box 原生支持 XHTTP，而是 Selector 在特定条件下改用 Xray。显式命名的 Sing-box Core 不适用该自动回退。

### 2.2 xbnode：XHTTP 自动切核规则

xbnode 2.3 管理脚本明确实现以下选择逻辑：

| 协议 | TCP / WS / gRPC 等常规传输 | XHTTP / SplitHTTP |
|---|---|---|
| VMess | 按所选内核及 Xboard-Node 构建器处理 | → 自动选择 Xray |
| VLESS | 按所选内核及 Xboard-Node 构建器处理 | → 自动选择 Xray |
| Trojan | 按所选内核及 Xboard-Node 构建器处理 | → 自动选择 Xray |

**重要边界：** xbnode 脚本中的 `select_kernel()` 对 XHTTP / SplitHTTP 执行自动切换，但没有像 AriNode 一样对每一种常规传输组合设置完整的逐协议白名单。因此，本节不把未在脚本中逐项校验的传输组合表述为“已由管理脚本独立验证”。实际能否生成及运行，仍须以 Xboard-Node 1.13 对应内核的构建器和实机结果为准。

---

## 三、特殊协议与承载方式

| 协议 | xbnode | AriNode | 关键约束 |
|---|---|---|---|
| Hysteria 1 | Sing-box | Sing-box | QUIC / UDP；须明确 `version=1`，并提供有效上行、下行带宽参数 |
| Hysteria 2 | Sing-box、Xray | Sing-box | QUIC / UDP；xbnode 的 Xray 仅按 HY2 处理 |
| TUIC v5 | Sing-box | Sing-box | QUIC / UDP；仅 TUIC v5 |
| AnyTLS | Sing-box | Sing-box | 使用 TLS；需要有效证书配置 |
| Mieru | Sing-box | Sing-box | 支持 TCP / UDP；不应套用 VMess/VLESS/Trojan 的传输选项 |
| NaiveProxy | Sing-box | 不支持 | AriNode 无对应入站 |
| SOCKS | Sing-box | 不支持 | AriNode 无对应入站 |
| HTTP Proxy | Sing-box | 不支持 | AriNode 无对应入站 |

---

## 四、TLS 与 REALITY

TLS 和 REALITY 是安全配置，不是代理协议，也不是传输方式。是否需要普通 TLS 证书，必须结合协议、内核及面板下发的 `tls` / `security` 参数判断。

### 4.1 普通 TLS 与证书

| 项目 | xbnode | AriNode |
|---|---|---|
| 普通 TLS | 支持，按协议及后端字段判断 | 支持，按协议及后端字段判断 |
| 面板证书配置 | 校验 `cert_config` 模式、域名及必要字段 | 校验面板证书模式、路径及必要字段 |
| 本地证书 | 按需申请或导入 | 按需申请或导入 |
| HTTP-01 / DNS-01 | 按后端支持的证书配置执行 | 按后端支持的证书配置执行 |
| 自签名证书 | 受协议、客户端校验及面板配置限制 | 受协议、客户端校验及面板配置限制 |
| 证书与私钥匹配检查 | 支持 | 支持 |
| 域名 / SNI 校验 | 支持 | 支持 |

### 4.2 REALITY 支持边界

| 脚本 | 内核 | REALITY 支持范围 |
|---|---|---|
| xbnode | Sing-box | VLESS、Trojan |
| xbnode | Xray | VMess、VLESS、Trojan |
| AriNode | Sing-box / Xray | 按后端及管理脚本的协议、内核校验执行；须提供完整 REALITY 参数 |

REALITY 不需要普通 TLS 证书。参数不完整或协议/内核组合不符合校验规则时，管理脚本应停止配置，而不是继续申请普通证书来掩盖错误。

### 4.3 证书处理原则

1. REALITY 不申请普通 TLS 证书。
2. 未启用 TLS 的协议，不应被错误要求申请普通证书。
3. 启用普通 TLS 的协议必须具有可用证书配置。
4. 证书域名必须覆盖实际 SNI；通配符证书也必须符合域名匹配规则。
5. 面板证书配置优先级、字段名称及文件路径按对应后端实现校验，不能把两套后端的字段名混用。
6. 更换节点域名后，不得继续加载与新域名不匹配的旧证书。
7. Shadowsocks 原生入站不因普通 TLS 规则而自动要求证书；插件模式另行校验。

---

## 五、两套脚本的主要差异

| 对比项目 | xbnode | AriNode |
|---|---|---|
| 管理脚本版本 | 2.3 | 2.3 |
| 前端 | Xboard | Xboard |
| 后端 | Xboard-Node 1.13 | AriNode |
| 双内核 | Sing-box / Xray | Sing-box / Xray |
| NaiveProxy | Sing-box | 不支持 |
| SOCKS | Sing-box | 不支持 |
| HTTP Proxy | Sing-box | 不支持 |
| Hysteria 1 | Sing-box | Sing-box |
| Hysteria 2 | Sing-box、Xray | Sing-box |
| TUIC v5 | Sing-box | Sing-box |
| AnyTLS | Sing-box | Sing-box |
| Mieru | Sing-box | Sing-box |
| VMess / VLESS + XHTTP | 自动选择 Xray | 未命名 Sing-box Core 才自动回退 Xray |
| Trojan + XHTTP | 自动选择 Xray | 明确拦截 |
| 常规传输白名单 | 由后端构建器处理；脚本未对所有组合建立同等粒度的白名单 | 脚本对 VMess、VLESS、Trojan 设置逐项白名单 |

---

## 六、兼容性校验原则

### 6.1 协议识别

- 正确识别面板下发的协议名称。
- 对 `ss`、`hy2`、`hysteria2` 等别名进行有边界的归一化。
- 不得把未注册的协议误识别为已支持协议。
- Hysteria 必须正确读取版本字段，避免客户端与服务端分别按不同默认版本运行。

### 6.2 内核选择

- 根据协议、传输方式、节点 Core 配置及后端注册情况选择内核。
- 自动切换必须有明确条件和提示。
- 用户显式指定的命名 Core 不得被静默替换。
- 不支持的组合必须在写入配置前明确报错。

### 6.3 传输方式

- 必须同时校验协议和传输方式。
- 不得仅凭某内核支持某种传输方式，就推断所有协议都支持。
- 对脚本没有独立白名单的组合，应明确标记为由后端构建器处理，不应宣称已经完成脚本级逐项验证。

### 6.4 证书管理

- 依据协议、内核及 TLS / REALITY 参数判断证书需求。
- 校验面板证书配置的真实字段名、域名、路径、有效期及证书私钥匹配关系。
- 不得加载与当前节点域名不匹配的旧证书。

### 6.5 配置安全

- 配置生成前完成协议、内核、传输及安全参数校验。
- 不支持的配置不得静默跳过或降级。
- 配置失败不得破坏原有可用配置。

---

## 七、常见误解

| 容易误解为 | 实际情况 |
|---|---|
| Xboard 前端注册了某协议，后端就一定支持 | 前端注册不等于后端实现 |
| 后端有配置构建函数，协议就一定可用 | 构建函数存在不等于已在实际协议注册表中启用 |
| Sing-box 支持的协议，Xray 也支持 | 两种内核的协议范围不同 |
| 某内核支持某种传输方式，所有协议都能用 | 传输方式必须与具体协议组合校验 |
| 自动切换内核等于原内核原生支持 | 自动切换只是改变实际执行内核 |
| 两套脚本的相同菜单代表底层能力相同 | 菜单统一不代表后端协议实现相同 |
| 本文档列出的是所有理论能力 | 本文档只列出当前源码及管理脚本可确认的支持范围 |
