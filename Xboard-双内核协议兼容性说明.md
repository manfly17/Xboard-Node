# Xboard 双内核协议兼容性说明

适用对象：`xbnode`、`AriNode` 管理脚本

> 本文档说明两套管理脚本对 Sing-box / Xray 双内核的协议与传输方式支持情况。
> **兼容性以对应后端源码及管理脚本的实际实现为准，不以协议理论上是否支持作为判断依据。**

**状态图例**

| 标识 | 含义 |
| :---: | --- |
| ✓ | 支持 |
| ✗ | 不支持 |
| → | 自动切换内核 |
| * | 有条件支持 |

---

## 一、30 秒速览

- 两套脚本均为**双内核架构**，但协议覆盖范围并不一致，不能互相套用。
- **`xbnode`**：Sing-box 覆盖面最广，Xray 主要承担传统代理协议及相关传输。
- **`AriNode`**：Sing-box 支持 VMess、VLESS、Trojan、Shadowsocks、Hysteria、TUIC、AnyTLS、Mieru；Xray 仅 VMess、VLESS、Trojan、Shadowsocks。
- **NaiveProxy、SOCKS、HTTP Proxy 仅 `xbnode` 支持**，`AriNode` 不提供这三类入站。
- **QUIC 类协议中只有 Hysteria 2 的 Xray 可用**，且仅在 `xbnode` 下成立。
- **XHTTP / SplitHTTP 依赖 Xray**：`xbnode` 自动切核；`AriNode` 按协议规则处理，其中 **Trojan 必须拦截**。

---

## 二、协议支持矩阵

### 2.1 常规代理协议

| 代理协议 | xbnode / Sing-box | xbnode / Xray | AriNode / Sing-box | AriNode / Xray |
| --- | :---: | :---: | :---: | :---: |
| VMess | ✓ | ✓ | ✓ | ✓ |
| VLESS | ✓ | ✓ | ✓ | ✓ |
| Trojan | ✓ | ✓ | ✓ | ✓ |
| Shadowsocks | ✓ | ✓ | ✓ | ✓ |
| SOCKS | ✓ | ✗ | ✗ | ✗ |
| HTTP Proxy | ✓ | ✗ | ✗ | ✗ |
| NaiveProxy | ✓ | ✗ | ✗ | ✗ |

### 2.2 特殊协议

| 代理协议 | xbnode / Sing-box | xbnode / Xray | AriNode / Sing-box | AriNode / Xray |
| --- | :---: | :---: | :---: | :---: |
| Hysteria 1 | ✓ | ✗ | ✓ | ✗ |
| Hysteria 2 | ✓ | ✓ | ✓ | ✗ |
| TUIC v5 | ✓ | ✗ | ✓ | ✗ |
| AnyTLS | ✓ | ✗ | ✓ | ✗ |
| Mieru | ✓ | ✗ | ✓ | ✗ |

---

## 三、传输方式兼容性

传输方式**必须结合「代理协议 + 运行内核」共同判断**，不能脱离协议单独认定某种传输方式可用。

| 脚本 | 协议 | Sing-box 可用传输 | Xray 可用传输 |
| --- | --- | --- | --- |
| xbnode | VMess | TCP、WS、gRPC、HTTPUpgrade、HTTP/H2 | TCP、WS、gRPC、HTTPUpgrade、XHTTP、SplitHTTP |
| xbnode | VLESS | TCP、WS、gRPC、HTTPUpgrade、HTTP/H2 | TCP、WS、gRPC、HTTPUpgrade、XHTTP、SplitHTTP |
| xbnode | Trojan | TCP、WS、gRPC、HTTPUpgrade、HTTP/H2 | TCP、WS、gRPC、HTTPUpgrade、HTTP/H2、XHTTP、SplitHTTP |
| AriNode | VMess | TCP、WS、gRPC、HTTPUpgrade、HTTP/H2 | TCP、WS、gRPC、HTTPUpgrade、XHTTP、SplitHTTP |
| AriNode | VLESS | TCP、WS、gRPC、HTTPUpgrade、HTTP/H2 | TCP、WS、gRPC、HTTPUpgrade、XHTTP、SplitHTTP |
| AriNode | Trojan | TCP、WS、gRPC、HTTPUpgrade、HTTP/H2 | TCP、WS、gRPC |

**内核切换与限制**

| 场景 | 规则 |
| --- | --- |
| xbnode：VMess / VLESS / Trojan + XHTTP / SplitHTTP | → 自动选择 Xray 内核 |
| AriNode：VMess / VLESS + XHTTP / SplitHTTP | → 按兼容规则选择 Xray |
| AriNode：Trojan + XHTTP / SplitHTTP | ✗ 不支持，必须明确拦截 |
| 任意脚本：显式指定的内核与传输不兼容 | 不得生成无法运行的配置 |

---

## 四、特殊协议要点

| 协议 | 版本 / 承载 | xbnode | AriNode | 关键约束 |
| --- | --- | --- | --- | --- |
| Hysteria 1 | v1 / QUIC（UDP） | Sing-box | Sing-box | 面板标识使用 `hysteria`，由 `version` 区分；HY1 必须提供有效的上行与下行带宽参数 |
| Hysteria 2 | v2 / QUIC（UDP） | Sing-box、Xray | Sing-box | AriNode 必须显式指定 HY1 或 HY2，不得依赖不一致的默认版本 |
| TUIC | v5 / QUIC（UDP） | Sing-box | Sing-box | Xray 不支持 |
| AnyTLS | 普通 TLS | Sing-box | Sing-box | 需要有效的普通 TLS 证书 |
| Mieru | TCP、UDP | Sing-box | Sing-box | 仅支持 TCP / UDP，其他传输方式均不支持 |
| NaiveProxy | — | Sing-box | ✗ | AriNode 不提供入站支持 |
| SOCKS | — | Sing-box | ✗ | AriNode 不提供入站支持 |
| HTTP Proxy | — | Sing-box | ✗ | AriNode 不提供入站支持 |

---

## 五、TLS 与 REALITY

TLS 与 REALITY 属于**安全配置**，既不是代理协议，也不是传输方式，不参与协议兼容矩阵的判断。

| 能力 | xbnode | AriNode |
| --- | :---: | :---: |
| 普通 TLS | 支持 | 支持 |
| REALITY | 按协议及内核规则支持 | 按协议及内核规则支持 |
| 本地证书 | 按需配置 | 按需配置 |
| 面板证书 | 按后端配置规则处理 | 按后端配置规则处理 |
| 自动申请证书 | 按 TLS 状态判断 | 按 TLS 状态判断 |
| 自签名证书 | 按配置策略处理 | 按配置策略处理 |
| 证书文件导入 | 支持 | 支持 |

**证书判断原则**

1. REALITY **不需要**普通 TLS 证书。
2. 未启用 TLS 的普通协议，**不应**强制申请证书。
3. 启用普通 TLS 的协议，**必须**有有效证书配置。
4. 证书域名必须与实际 SNI 匹配。
5. 面板证书的配置优先级与有效性，必须按对应后端规则校验。
6. 更换节点域名后，不得继续加载与新域名不匹配的旧证书。

---

## 六、兼容性校验原则

两套管理脚本应统一遵循以下原则。

### 6.1 协议识别

- 正确识别面板下发的协议名称。
- 正确处理协议别名，例如 `ss`、`hy2`、`hysteria2`。
- 不得将不支持的协议错误识别为其他协议。

### 6.2 内核选择

- 根据协议、传输方式与内核注册情况选择运行内核。
- 自动切换必须有明确规则。
- 用户显式指定内核时，不得静默切换或绕过兼容性限制。

### 6.3 传输方式

- 必须同时校验协议与传输方式。
- 不允许仅凭 Xray 或 Sing-box 支持某种传输方式，就判定所有协议均兼容。
- 不支持的组合必须在生成配置前明确报错。

### 6.4 证书管理

- 依据 TLS / REALITY 状态准确判断证书需求。
- 不得为无需普通证书的协议错误申请证书。
- 不得加载与当前节点域名不匹配的旧证书。

### 6.5 配置安全

- 配置生成前完成协议、内核、传输及安全参数校验。
- 不支持的配置不得静默跳过。
- 配置失败不得破坏原有可用配置。

---

## 七、常见误解

| 容易误解为 | 实际情况 |
| --- | --- |
| Xboard 前端注册了某协议，后端就一定支持 | 前端注册 ≠ 后端支持 |
| 后端有配置构建函数，协议就一定可用 | 有构建函数 ≠ 已在实际注册列表中启用 |
| Sing-box 支持的协议，Xray 也支持 | 两内核能力不同，需分别判断 |
| 某内核支持某种传输方式，所有协议都能用 | 传输方式受协议限制，必须成对校验 |
| 自动切换内核 = 原内核原生支持该协议 | 切核只是换执行内核，不代表原内核具备该能力 |
| 本文档覆盖了两套后端的全部理论能力 | 本文档只记录**当前版本的实际兼容性** |

> 最终兼容性以 Xboard 前端、对应后端源码以及两套 2.3 管理脚本的实际实现为准。

> （注：部分内容由豆包 AI 生成）