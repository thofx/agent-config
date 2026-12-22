# 接口契约常用写法

何时读：要实现三态更新、幂等键、第三方验签或设置 HTTP 超时的时候。

## 三态更新（区分没传与传 null）

`Optional` 字段配合 `Jdk8Module`（Spring Boot 默认已注册）：没传时字段为 null，传 null 时为 `Optional.empty()`。

```java
public class UserPatchRequest {

    private Optional<String> remark;

    private Optional<LocalDate> birthday;

    public Optional<String> getRemark() {
        return remark;
    }

    public void setRemark(Optional<String> remark) {
        this.remark = remark;
    }

    public Optional<LocalDate> getBirthday() {
        return birthday;
    }

    public void setBirthday(Optional<LocalDate> birthday) {
        this.birthday = birthday;
    }
}
```

```java
public void patch(User user, UserPatchRequest request) {
    // 字段为 null 表示没传，不改；Optional.empty() 表示清空
    if (request.getRemark() != null) {
        user.setRemark(request.getRemark().orElse(null));
    }
    if (request.getBirthday() != null) {
        user.setBirthday(request.getBirthday().orElse(null));
    }
}
```

- 请求对象字段不能给初始值 `Optional.empty()`，否则没传也变成清空。
- 落库时要用能写入 null 的更新语句，`updateByPrimaryKeySelective` 会再次忽略 null。
- Go 用指针只能区分「没传或 null」与「有值」，要区分三态需自定义 `UnmarshalJSON` 或先解析成 `map[string]json.RawMessage`。

## 幂等键

```sql
CREATE TABLE idempotency_record (
    user_id      BIGINT       NOT NULL,
    idem_key     VARCHAR(64)  NOT NULL,
    request_hash VARCHAR(64)  NOT NULL,
    biz_id       BIGINT,
    created_at   TIMESTAMP    NOT NULL,
    PRIMARY KEY (user_id, idem_key)
);
```

处理流程，全部在一个事务里：

1. 插入记录。主键冲突说明已处理过或正在处理。
2. 冲突时查出记录：`request_hash` 不同返回参数错误；相同则按 `biz_id` 返回原结果。
3. 插入成功后执行业务，回填 `biz_id`，提交。

- 并发的第二个请求会在插入时等第一个事务结束。第一个提交则冲突，第一个回滚则插入成功并正常执行，不需要额外的锁。
- PostgreSQL 里唯一冲突会让当前事务进入失败状态，后续语句全部报错。用 `INSERT ... ON CONFLICT DO NOTHING` 并检查影响行数，不要靠捕获异常。
- 事务里包含外部调用（如付款）时不能只靠这张表，要先落「处理中」状态，再用对方的幂等键调用。
- 记录按时间清理，保留期要长于客户端的最长重试时间，经验值 24 小时到 7 天。

## 第三方回调验签

```java
import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.security.MessageDigest;
import javax.crypto.Mac;
import javax.crypto.spec.SecretKeySpec;

public final class WebhookSignature {

    private static final long MAX_SKEW_SECONDS = 300;

    private WebhookSignature() {
    }

    /**
     * @param rawBody 原始请求体字节，不能用反序列化后再序列化的内容
     */
    public static boolean verify(byte[] rawBody, long timestampSeconds, String signatureHex,
                                 byte[] secret, long nowSeconds) {
        if (signatureHex == null || Math.abs(nowSeconds - timestampSeconds) > MAX_SKEW_SECONDS) {
            return false;
        }
        String expected;
        try {
            Mac mac = Mac.getInstance("HmacSHA256");
            mac.init(new SecretKeySpec(secret, "HmacSHA256"));
            mac.update((timestampSeconds + ".").getBytes(StandardCharsets.UTF_8));
            expected = toHex(mac.doFinal(rawBody));
        } catch (GeneralSecurityException e) {
            throw new IllegalStateException("HmacSHA256 不可用", e);
        }
        // 常量时间比较，避免按响应耗时猜出签名
        return MessageDigest.isEqual(
                expected.getBytes(StandardCharsets.US_ASCII),
                signatureHex.toLowerCase(java.util.Locale.ROOT).getBytes(StandardCharsets.US_ASCII));
    }

    private static String toHex(byte[] bytes) {
        StringBuilder sb = new StringBuilder(bytes.length * 2);
        for (byte b : bytes) {
            sb.append(Character.forDigit((b >> 4) & 0xF, 16)).append(Character.forDigit(b & 0xF, 16));
        }
        return sb.toString();
    }
}
```

签名串的拼法（分隔符、字段顺序、编码）以对方文档为准，上线前用对方给的样例数据写一条单元测试。

## HTTP 客户端超时

```java
@Bean
public RestTemplate thirdPartyRestTemplate(RestTemplateBuilder builder) {
    return builder
            .setConnectTimeout(Duration.ofSeconds(3))
            .setReadTimeout(Duration.ofSeconds(10))
            .build();
}
```

- Spring Boot 3.4 起这两个方法改名为 `connectTimeout`、`readTimeout`，旧名已弃用。
- 读取超时是两次收到数据之间的间隔，不是总时长。对方每隔几秒吐一点数据时，请求可以无限拖下去，需要总时长限制时放到带超时的任务里执行。
- Go 的 `http.Client{Timeout: 10 * time.Second}` 是总时长，包含读响应体。下载大文件时改用 `context` 控制。
- Apache HttpClient 还要设「从连接池取连接」的超时，否则连接池耗尽时一直等。
