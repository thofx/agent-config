---
name: external-system-debugging
description: bug 牵涉浏览器、富文本编辑器、剪贴板、CDN/WAF/反向代理、IM 平台、第三方 API、操作系统等外部系统，或代码输出由它们处理时触发。先抓真实数据再推理。关键词：粘贴异常、跨平台显示不一致、空响应体、403/502/504、CORS、只在线上出现。
---

# 外部系统问题排查

外部系统的行为不在代码里，读代码推不出来。**先抓真实数据，再做假设。**

项目自身规范优先于本技能。通用调试流程仍按项目或 `superpowers:systematic-debugging` 走，本技能只补充取证部分。

## 1. 什么时候用

满足任意两项，就按外部系统处理：

- 由第三方、平台或浏览器实现，不是自己的代码
- 文档不全，或存在文档没写的行为
- 加不了日志和断点，只能看输入和输出
- 同样的输入，在不同环境结果不同

写代码时也适用：内容要粘贴或推送到公众号、博客、文档、IM；用到 Clipboard、拖拽、文件系统 API；调用经过 CDN / WAF 的接口。先抓一份真实样本，再写转换逻辑。

**硬性规则：凭推理的修复连续两次无效，第三次必须停下来取证。** 两次无效说明对系统的理解是错的，继续猜只会叠加无用代码。前两次的无效修改要撤掉。

## 2. 第一步抓什么

| 现象所在 | 先抓 | 方法 |
|---|---|---|
| 粘贴、复制 | 剪贴板里的原始 HTML 和全部 MIME 类型 | 第 3 节的 paste 监听 |
| 第三方编辑器、富文本 | 粘贴前后两份 DOM，做 diff | Elements 面板 Copy outerHTML |
| 跨浏览器、WebView | 出问题的那台设备的截图、DOM、UA、实际加载的资源 | Android 用 `chrome://inspect`，iOS 用 Safari 开发菜单 |
| 第三方 HTTP API | 完整的请求和响应，含响应头和响应体原文 | `curl -v`、代理抓包（mitmproxy、Charles） |
| CDN / WAF / 反向代理 | 响应头、耗时分段、直连源站的结果 | 第 3 节的 curl |
| IM 平台（微信、钉钉、飞书） | 发出的原始报文、接口返回、接收端真机截图 | 不能只看发送端预览 |
| 只在线上出现 | 线上那次请求的 HAR、request id、对应时刻的网关和应用日志 | 第 3 节的 HAR |

保留原始格式：HTML 用 `outerHTML`，不用 `innerText`；响应体存文件，不要只看终端里截断的部分；怀疑编码或不可见字符时用 `xxd` 看字节。

用户描述的现象可能不准确，截图和原始数据才算事实。

## 3. 给用户的采集命令

先说明要抓什么、为什么、结果发回哪一部分，再给命令。脱敏见第 6 节。

**接口耗时分段和出口**

```bash
curl -sS -o body.txt -D headers.txt \
  -w 'dns=%{time_namelookup} tcp=%{time_connect} tls=%{time_appconnect} ttfb=%{time_starttransfer} total=%{time_total} code=%{http_code} size=%{size_download} ip=%{remote_ip}\n' \
  'https://api.example.com/orders'
```

各项是从开始累计的秒数。`ttfb - tls` 大说明服务端或中间层慢，`total - ttfb` 大说明传输慢。`ip` 是 `127.0.0.1` 说明走了本机代理，加 `--noproxy '*'` 再测一次。

**完整握手和头部，并遮盖凭据**

```bash
curl -v -X POST 'https://api.example.com/orders' \
  -H 'Content-Type: application/json' -H 'User-Agent: <代码里实际的 UA>' \
  -d '{"id":1}' 2>&1 | sed -E 's/^([<>] (authorization|cookie|set-cookie|x-api-key):).*/\1 ***/I'
```

复现时请求头、方法、请求体要和代码发出的一致。少了 UA 或 `Content-Type`，结论就不能套用。用 `curl -I` 测到的是 HEAD 请求，很多服务对它的处理与 GET 不同。

**绕过 CDN 直连源站**（域名、SNI、Host 都不变，只换 IP）

```bash
curl -v --noproxy '*' --resolve 'api.example.com:443:<源站IP>' 'https://api.example.com/orders'
```

**粘贴内容**：在目标页面的 Console 执行，然后在页面上粘贴一次。

```javascript
document.addEventListener('paste', (e) => {
  for (const type of e.clipboardData.types) {
    console.log(`[${type}]`, e.clipboardData.getData(type))
  }
}, { capture: true, once: true })
```

**页面 DOM**：Console 里 `copy(document.querySelector('<选择器>').outerHTML)`，内容直接进剪贴板。

**HAR**：DevTools → Network，勾选 Preserve log，复现一次，右键导出 HAR。

**跨系统读剪贴板**（Windows、macOS、Linux 命令）和各平台差异见 `references/template-browser-paste-format.md`。

## 4. 二分法定位在哪一层

把链路写出来：`客户端 → 本机代理 → DNS → CDN → WAF → 反向代理 → 应用 → 下游`。每次从中间切一刀，只改一个变量：

| 对比 | 结果不同说明 |
|---|---|
| 浏览器 与 curl（请求头完全相同） | 浏览器行为：CORS、混合内容、扩展、缓存、Service Worker |
| 代码 与 curl | HTTP 客户端差异：协议版本、UA、TLS、压缩、重定向 |
| 走 CDN 与直连源站 | 问题在 CDN / WAF |
| 服务器上请求 `127.0.0.1` 与从外部请求 | 问题在反向代理或防火墙 |
| GET 与 POST 同一路径 | WAF 请求体规则、请求体大小限制、协议升级 |
| 小请求体与大请求体、普通内容与可疑内容 | 大小限制或 WAF 内容规则 |
| 换网络（手机热点） | 出口 IP 被限制，或公司代理改写 |

最有力的证据是应用访问日志：同一个 request id 或时间点，**应用没收到请求，就不要再改应用代码**。

## 5. 常见特征对照

| 特征 | 优先怀疑 | 怎么确认 |
|---|---|---|
| 响应体为空，响应头极少，缺少该 API 平时都有的头 | 中间层直接拒绝，不是业务错误 | 与一次正常响应的头对比；直连源站 |
| 403，HTML 里有 `Just a moment`，或头里有 `cf-mitigated: challenge` | Cloudflare 质询，程序无法通过 | 让对方加白名单或换 API 域名，不要伪造浏览器绕过 |
| 期望 JSON，解析报 `Unexpected token '<'` | 拿到了网关错误页、登录页或 SPA 的 `index.html` | 看状态码、`Content-Type`、响应体前 200 字节 |
| 502 | 网关连不上应用，或应用中途断开：没启动、崩溃、端口错、响应头过大 | 网关 error log 的原文 |
| 504（Cloudflare 是 524），耗时接近整数，如 30s、60s、100s | 某一层超时 | 用耗时对照每层的超时配置；慢任务改异步，见 `async-task-pattern` |
| 413 | 请求体超过某一层限制 | 逐层查，Nginx `client_max_body_size` 默认 1m |
| 控制台报 CORS，状态是 4xx/5xx 或 `(failed)` | 多数是误报：网关错误页没带 CORS 头 | 用 curl 看真实状态码，先修那个错误 |
| CORS 且预检 `OPTIONS` 失败 | 网关或鉴权拦截了 OPTIONS | 单独用 curl 发 OPTIONS |
| 页面正常，部分资源 `blocked:mixed-content` | HTTPS 页面加载 HTTP 资源 | 应用是否识别 `X-Forwarded-Proto` |
| GET 正常，POST 失败 | WAF 规则，或客户端协议问题 | 见 `references/case-http-cdn-waf.md` |
| 流式输出（SSE）一次性返回 | 中间层缓冲 | 直连对比，查 `proxy_buffering` 与压缩 |
| 更新后部分用户仍是旧内容 | CDN 或浏览器缓存 | `Age`、`X-Cache`、`Cache-Control`、文件名是否带 hash |

`Server: cloudflare`、`Via`、`X-Cache`、`cf-ray` 只说明请求**经过**了中间层，正常响应也带这些头，不能单凭它们断定是中间层拦截。

## 6. 证据、排除项与脱敏

排查超过两轮时，在回复里维护一张表，避免重复试错：

| 假设 | 证据（原始数据） | 结论 |
|---|---|---|
| WAF 拦截请求体 | 直连源站 200，走 CDN 403 | 成立 |
| 证书过期 | `curl -v` 显示有效期到明年 | 排除 |

- 每个假设都要能指向一段抓到的数据，写不出来就还是猜测。
- 没测过的浏览器或版本写「未测试」，不写「应该支持」。
- 发出和保存前去掉：`Authorization`、`Cookie`、`Set-Cookie`、URL 里的 token 和签名、手机号、内网地址。HAR 里这些都有，Chrome 130+ 默认导出已脱敏的版本，但响应体不会处理。只要求用户发必要的那一条请求。
- 已经泄露到聊天或工单里的凭据，提醒用户更换。

## 7. 修复

- 先弄清真实行为，再决定要不要兜底。用 `try/catch` 或全局 polyfill 盖住没弄懂的现象，下次会换个样子再出现。
- 一次只改一个变量，用同一份抓到的数据验证。
- 抓到的样本（脱敏后）做成测试用例，这是防止复发最便宜的办法。
- 给第三方行为写注释，说明实测的平台、版本和日期。
- 问用户是否把案例沉淀到本技能的 `references/`。命名 `case-{系统}-{症状}.md`，写现象、走过的弯路、根因、修复、教训；不写项目名、内部地址和凭据。还没发生、只预留采集方法的用 `template-` 前缀，填完后改名。

## 8. 案例库

遇到相近的现象时先读：

- `references/case-http-cdn-waf.md`：响应体为空、GET 正常 POST 异常
- `references/case-csdn-paste-list.md`：粘贴到某些编辑器后，列表编号全变成 1，间距很大
- `references/case-proxy-keyword-misjudge.md`：正常长文章被当成网关错误，关键词匹配误判
- `references/template-browser-paste-format.md`：各平台剪贴板采集命令与差异
