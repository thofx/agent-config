# 调用外部 HTTP 接口

## 必须设置超时

`new RestTemplate()` 默认**没有任何超时**，对方不响应时线程一直卡住，直到 Web 线程池耗尽。

| 超时 | 含义 | 起点（经验值） |
|---|---|---|
| 连接超时 | 建立 TCP 连接 | 1~5 秒 |
| 读取超时 | **两次数据包之间**的间隔，不是总时长 | 按接口 P99 的 2~3 倍 |
| 从连接池取连接 | 池满时等待，常被漏掉 | 1~3 秒 |

- 读取超时管不住「一直缓慢返回数据」的接口，需要总时长上限时，在外层用 `Future` 超时。
- 上游超时要大于下游超时乘以尝试次数，否则上游已放弃，下游还在重试。

## 连接池

- Apache HttpClient 默认每个域名只有 **2** 个连接（4.x），总共 20 个。只调用一两个域名时，并发会被限制在 2，表现为接口排队变慢。按并发量设置 `maxPerRoute`。
- 客户端做成单例。每次请求都新建，会不断产生连接和线程。
- 响应体必须读完或关闭，否则连接不归还，池子很快耗尽。
- 对方会主动关闭空闲连接，复用时报 `NoHttpResponseException` 或 `Connection reset`。开启空闲连接清理，时间短于对方的 keep-alive。

**Spring Boot 2.x（Apache HttpClient 4）：**

```java
@Bean
public RestTemplate partnerRestTemplate() {
    RequestConfig config = RequestConfig.custom()
            .setConnectTimeout(3000)
            .setSocketTimeout(10000)
            .setConnectionRequestTimeout(2000)
            .build();
    CloseableHttpClient client = HttpClients.custom()
            .setDefaultRequestConfig(config)
            .setMaxConnTotal(100)
            .setMaxConnPerRoute(50)
            .evictIdleConnections(30, TimeUnit.SECONDS)
            .build();
    return new RestTemplate(new HttpComponentsClientHttpRequestFactory(client));
}
```

**Spring Boot 3.x（Apache HttpClient 5）：**

```java
@Bean
public RestTemplate partnerRestTemplate() {
    ConnectionConfig connectionConfig = ConnectionConfig.custom()
            .setConnectTimeout(Timeout.ofSeconds(3))
            .build();
    PoolingHttpClientConnectionManager manager = PoolingHttpClientConnectionManagerBuilder.create()
            .setDefaultConnectionConfig(connectionConfig)
            .setMaxConnTotal(100)
            .setMaxConnPerRoute(50)
            .build();
    RequestConfig requestConfig = RequestConfig.custom()
            .setResponseTimeout(Timeout.ofSeconds(10))
            .setConnectionRequestTimeout(Timeout.ofSeconds(2))
            .build();
    CloseableHttpClient client = HttpClients.custom()
            .setConnectionManager(manager)
            .setDefaultRequestConfig(requestConfig)
            .evictIdleConnections(TimeValue.ofSeconds(30))
            .build();
    // 保留 Content-Length，原因见下一节
    return new RestTemplate(new BufferingClientHttpRequestFactory(
            new HttpComponentsClientHttpRequestFactory(client)));
}
```

Boot 2.x 配 HttpClient 5、或 3.x 配 HttpClient 4 都不行，类型对不上。

**JDK 11+ 自带的 `HttpClient`（不想引入依赖时）：**

```java
private static final HttpClient CLIENT = HttpClient.newBuilder()
        .version(HttpClient.Version.HTTP_1_1)
        .connectTimeout(Duration.ofSeconds(3))
        .build();

String postJson(String url, String json) throws IOException, InterruptedException {
    HttpRequest request = HttpRequest.newBuilder(URI.create(url))
            .timeout(Duration.ofSeconds(10))
            .header("Content-Type", "application/json")
            .header("Accept", "application/json")
            .POST(HttpRequest.BodyPublishers.ofString(json))
            .build();
    HttpResponse<String> response = CLIENT.send(request, HttpResponse.BodyHandlers.ofString());
    if (response.statusCode() / 100 != 2) {
        throw new IOException("HTTP " + response.statusCode() + ", body=" + response.body());
    }
    return response.body();
}
```

默认会尝试 HTTP/2，对 `http://` 地址会带上 `Upgrade: h2c` 请求头，个别老网关不接受。遇到兼容问题固定成 `HTTP_1_1`。

## 第三方接口 POST 返回 412 / 403 空响应

**现象**（调用微信等国内平台的服务端接口时遇到过，例如获取手机号）：

- GET 正常，POST 返回 412 或 403
- 响应体为空，响应头只有 `Connection`、`Content-Length: 0`，没有该平台平时会带的头

这说明请求被 CDN / WAF 拦截，**没有到达对方的业务代码**，去查 token 和参数是浪费时间。

**常见原因：**

1. **没有 `Content-Length`**。Spring 6.1（Boot 3.2）起，`RestTemplate` / `RestClient` 不再缓冲请求体，JSON 请求改用 `Transfer-Encoding: chunked` 发送，有些网关直接拒绝。升级 Boot 后突然出现时首先查这一条。用 `BufferingClientHttpRequestFactory` 包一层即可恢复。
2. **默认的 `HttpURLConnection` 行为**。`RestTemplate` 不配置时用它，`User-Agent` 是 `Java/版本号`，有的 WAF 会拦。换成 Apache HttpClient 或 JDK `HttpClient`。

**排查顺序：**

1. 看响应体和响应头，判断是否到达了对方业务。
2. 同一地址用 `curl -v` 发同样的内容。`curl` 成功而 Java 失败，就是客户端差异。
3. 打印 Java 实际发出的请求头（Apache 开 `org.apache.http.headers` 或 `org.apache.hc.client5.http.headers` 的 DEBUG；或把地址指向本地的 `nc -l 8080`），与 `curl` 逐项对比。日志里会有 token，只在本地开。
4. 换一个客户端实现验证。

涉及外部系统的问题先抓真实数据再改，见 external-system-debugging。

## 重试与安全

- 只重试幂等请求，或对方支持幂等号的请求。读取超时**不代表对方没处理**，支付、下单超时后要先查询结果。
- 重试限制次数，间隔递增并加随机量。4xx 不重试（429 除外，按 `Retry-After` 等待）。
- `HttpURLConnection` 在连接异常断开时可能自动重发一次 POST，可用 `-Dsun.net.http.retryPost=false` 关闭。
- `RestTemplate` 默认对 4xx / 5xx 抛异常，响应体在 `HttpStatusCodeException.getResponseBodyAsString()` 里，要记录下来。
- HTTP 200 不等于业务成功，还要检查响应体里的错误码。
- URL 参数用占位符 `getForObject("...?q={q}", String.class, q)`。先手动编码再传入会被编码两次，`%` 变成 `%25`。
- 地址由用户填写时（回调、Webhook），要拒绝本机、内网和云元数据地址，并防止通过重定向绕过。
- 不要为了绕过证书错误信任所有证书，把对方的 CA 导入信任库。
