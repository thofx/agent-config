# 案例：第三方 API 返回空响应体，响应头极少

## 现象

- 状态码 403 / 451 / 502 / 503，响应体为空
- 响应头很少，缺少该 API 正常时都有的头（`X-Request-Id`、`X-RateLimit-*` 等）
- 常见伴随现象：GET 正常，POST 失败；本机正常，服务器上失败

## 怀疑顺序

1. **中间层拦截**（CDN、WAF、反向代理）。业务错误通常有 JSON 响应体和完整的头。
2. **HTTP 客户端差异**（协议版本、UA、TLS）。
3. 前两项排除后，才考虑 API 的业务错误。

## 诊断

**先用 curl 复现**，请求头和请求体与代码一致：

- curl 也失败：与客户端无关，查中间层、出口 IP、请求内容。
- curl 成功：客户端问题，把代码实际发出的请求打到自己的回显服务或 mitmproxy，逐项对比。

**识别中间层**：

| 响应头 | 含义 |
|---|---|
| `Server: cloudflare`、`cf-ray` | 经过 Cloudflare |
| `cf-mitigated: challenge` | 被 Cloudflare 质询拦截 |
| `X-Amz-Cf-Id`、`Via: ... (CloudFront)` | 经过 AWS CloudFront |
| `Via: 1.1 google` | 经过 Google Cloud 负载均衡 |
| `X-Cache: HIT/MISS`、`Age` | 经过缓存层 |

这些头在正常响应里也有，只说明经过。判断是谁生成的响应，要和正常响应对比，或者直连源站。`cf-ray` 的值可以提供给对方，在 WAF 日志里精确查到这次拦截。

## 常见根因

| 根因 | 特征 | 处理 |
|---|---|---|
| UA 缺失或是默认的库名 | 换成正常 UA 就通过 | 设置能标识自己的 UA，如 `order-service/1.2` |
| 频率限制 | 前几次成功，之后失败；可能带 `Retry-After` | 限速、退避重试 |
| 请求体命中规则（像 SQL 或脚本） | 只有特定内容失败 | 二分请求体内容，请对方加例外 |
| 出口 IP 或地区限制 | 换网络就正常，服务器上必现 | 申请 IP 白名单 |
| TLS 版本过低 | 握手阶段就断开，没有状态码 | 升级运行时，不要关闭证书校验 |
| 协议升级 | 只有 Java 程序失败，且是 `http://` 明文地址 | 见下 |

**Java 11+ 自带的 `java.net.http.HttpClient`** 默认使用 HTTP/2。访问 `http://` 地址时会带上 `Connection: Upgrade` 和 `Upgrade: h2c`，有些代理和服务器处理不了，表现为 4xx、空响应体或连接重置，带请求体的 POST 更容易中招。显式指定版本即可：

```java
HttpClient client = HttpClient.newBuilder()
        .version(HttpClient.Version.HTTP_1_1)
        .connectTimeout(Duration.ofSeconds(5))
        .build();
```

Spring 6.1+ 的 `RestClient` 在没有其他 HTTP 库时可能用的就是它。

## 教训

1. 响应体为空加响应头极少，是中间层拦截的典型特征，不要先去改业务参数。
2. GET 正常 POST 异常，从 WAF 请求体规则和客户端协议两个方向查。
3. 先用 curl 复现，再改代码。
4. 调用第三方时，失败日志要记录状态码、响应头和响应体前几百个字符，否则下次还是没有证据。
