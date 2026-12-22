# URL 组装与前端直传示例

何时读：要写 URL 组装类、签发上传凭证、确认上传结果，或前端直传代码时。

示例用 MinIO Java SDK 8.5.x。OSS、COS、S3 的 SDK 方法名不同，流程和检查点相同。

## 统一的 URL 组装

全项目只有这一处拼 URL 或签名。公开与私有是两个方法，由调用方按业务选择，不靠猜测路径。

```java
import java.io.UnsupportedEncodingException;
import java.net.URLEncoder;

public class StorageUrls {

    private final MinioClient signer;
    private final String bucket;
    private final String publicBaseUrl;

    /**
     * @param signer        用**外网地址**创建、并指定了 region 的客户端，只用来签名
     * @param publicBaseUrl 公开访问的前缀。CDN 或自定义域名通常不含 bucket，路径风格的地址要包含 bucket
     */
    public StorageUrls(MinioClient signer, String bucket, String publicBaseUrl) {
        this.signer = signer;
        this.bucket = bucket;
        this.publicBaseUrl = publicBaseUrl.replaceAll("/+$", "");
    }

    public String publicUrl(String key) {
        if (key == null || key.isEmpty()) {
            return null;
        }
        // 兼容历史数据：早期可能直接存了完整 URL。存量清理完后删掉这个分支
        if (key.startsWith("https://") || key.startsWith("http://")) {
            return key;
        }
        return publicBaseUrl + "/" + encodePath(key);
    }

    /** 调用前必须已校验当前用户对该文件的权限 */
    public String downloadUrl(String key, int expirySeconds, String fileName) {
        Map<String, String> params = new HashMap<>();
        // 让存储端返回 attachment，避免 HTML、SVG 在浏览器里直接执行
        params.put("response-content-disposition", "attachment; filename*=UTF-8''" + encode(fileName));
        try {
            return signer.getPresignedObjectUrl(GetPresignedObjectUrlArgs.builder()
                    .method(Method.GET).bucket(bucket).object(key)
                    .expiry(expirySeconds).extraQueryParams(params).build());
        } catch (Exception e) {
            throw new IllegalStateException("生成下载链接失败 key=" + key, e);
        }
    }

    private static String encodePath(String key) {
        return Arrays.stream(key.split("/", -1)).map(StorageUrls::encode).collect(Collectors.joining("/"));
    }

    private static String encode(String s) {
        try {
            return URLEncoder.encode(s, "UTF-8").replace("+", "%20");
        } catch (UnsupportedEncodingException e) {
            throw new IllegalStateException(e);
        }
    }
}
```

创建签名用的客户端：

```java
public static MinioClient signer(String publicEndpoint, String region, String accessKey, String secretKey) {
    return MinioClient.builder()
            // 浏览器实际访问的地址，如 https://files.example.com，不能带路径
            .endpoint(publicEndpoint)
            // 不指定 region 时，SDK 签名前会先请求服务端查询，外网地址在内网不通就会卡住
            .region(region)
            .credentials(accessKey, secretKey)
            .build();
}
```

服务端自己上传、读取用另一个内网地址的客户端，两者不要混用。

## 直传流程

1. 前端把文件名、大小、类型发给后端，后端按业务类型校验，生成 `tmp/` 下的 key 和 POST 表单凭证。
2. 前端直接上传到对象存储。
3. 前端通知后端完成，后端检查真实大小和文件头，复制到正式 key，写库。
4. `tmp/` 配生命周期规则，1 天后自动清理没有确认的文件。

必须有第 3 步的原因：凭证在有效期内可以重复使用，用户能在检查通过后再次覆盖。正式 key 从未给出上传凭证，就不会被覆盖。

```java
public class DirectUploadService {

    private static final long MAX_IMAGE_BYTES = 5L * 1024 * 1024;
    private static final int TICKET_MINUTES = 15;

    // 扩展名由服务端按类型决定，不从用户文件名里取
    private static final Map<String, String> IMAGE_TYPES = new HashMap<>();

    static {
        IMAGE_TYPES.put("image/jpeg", ".jpg");
        IMAGE_TYPES.put("image/png", ".png");
        IMAGE_TYPES.put("image/gif", ".gif");
    }

    private final MinioClient signer;
    private final MinioClient internal;
    private final String bucket;

    public DirectUploadService(MinioClient signer, MinioClient internal, String bucket) {
        this.signer = signer;
        this.internal = internal;
        this.bucket = bucket;
    }

    public Map<String, String> createTicket(long tenantId, long userId, String contentType, long size)
            throws Exception {
        String extension = IMAGE_TYPES.get(contentType);
        if (extension == null) {
            throw new BusinessException("只支持 JPG、PNG、GIF 图片");
        }
        if (size <= 0 || size > MAX_IMAGE_BYTES) {
            throw new BusinessException("图片不能超过 5 MB");
        }
        String key = tempPrefix(tenantId, userId) + UUID.randomUUID() + extension;

        PostPolicy policy = new PostPolicy(bucket, ZonedDateTime.now().plusMinutes(TICKET_MINUTES));
        policy.addEqualsCondition("key", key);
        policy.addEqualsCondition("Content-Type", contentType);
        // 由存储端强制限制大小；预签名 PUT 做不到这一点
        policy.addContentLengthRangeCondition(1, MAX_IMAGE_BYTES);

        // SDK 只返回签名相关字段，key 和 Content-Type 要自己补上
        Map<String, String> form = new LinkedHashMap<>();
        form.put("key", key);
        form.put("Content-Type", contentType);
        form.putAll(signer.getPresignedPostFormData(policy));
        return form;
    }

    /** @return 正式 key，由调用方与业务数据一起写库 */
    public String confirm(long tenantId, long userId, String tempKey) throws Exception {
        // 只能确认自己的临时文件，否则可以把别人的文件挂到自己名下
        if (tempKey == null || !tempKey.startsWith(tempPrefix(tenantId, userId)) || tempKey.contains("..")) {
            throw new BusinessException("文件不存在或已过期");
        }
        StatObjectResponse stat = internal.statObject(
                StatObjectArgs.builder().bucket(bucket).object(tempKey).build());
        if (stat.size() > MAX_IMAGE_BYTES) {
            throw new BusinessException("图片不能超过 5 MB");
        }
        String contentType = detectImageType(readHead(tempKey));
        if (contentType == null) {
            throw new BusinessException("文件内容不是支持的图片格式");
        }

        String key = "public/" + tenantId + "/images/" + UUID.randomUUID() + IMAGE_TYPES.get(contentType);
        Map<String, String> headers = new HashMap<>();
        headers.put("Content-Type", contentType);
        // 内容不变的 key 可以长期缓存
        headers.put("Cache-Control", "public, max-age=31536000, immutable");
        internal.copyObject(CopyObjectArgs.builder().bucket(bucket).object(key)
                // matchETag：检查之后又被覆盖的话，复制会失败
                .source(CopySource.builder().bucket(bucket).object(tempKey).matchETag(stat.etag()).build())
                .metadataDirective(Directive.REPLACE)
                .headers(headers)
                .build());
        return key;
    }

    private static String tempPrefix(long tenantId, long userId) {
        return "tmp/" + tenantId + "/" + userId + "/";
    }

    private byte[] readHead(String key) throws Exception {
        try (InputStream in = internal.getObject(
                GetObjectArgs.builder().bucket(bucket).object(key).offset(0L).length(16L).build())) {
            byte[] head = new byte[16];
            int read = 0;
            int n;
            // read 一次不保证读满
            while (read < head.length && (n = in.read(head, read, head.length - read)) > 0) {
                read += n;
            }
            return Arrays.copyOf(head, read);
        }
    }

    static String detectImageType(byte[] head) {
        if (startsWith(head, 0x89, 'P', 'N', 'G')) {
            return "image/png";
        }
        if (startsWith(head, 0xFF, 0xD8, 0xFF)) {
            return "image/jpeg";
        }
        if (startsWith(head, 'G', 'I', 'F', '8')) {
            return "image/gif";
        }
        return null;
    }

    private static boolean startsWith(byte[] data, int... prefix) {
        if (data.length < prefix.length) {
            return false;
        }
        for (int i = 0; i < prefix.length; i++) {
            if ((data[i] & 0xFF) != prefix[i]) {
                return false;
            }
        }
        return true;
    }
}
```

- 文件头检查只能防止误传和简单伪装，不能证明文件无害。安全主要靠：私有文件强制下载、公开目录只放白名单类型、用独立域名提供文件。
- docx、xlsx 的文件头都是 zip，要区分得继续看内部结构；宏、病毒需要专门扫描。

## 前端上传

不要用项目封装的 axios 实例：它会带上 `Authorization` 头。存储端同时收到两种鉴权方式会直接拒绝，而且等于把登录 token 发给了第三方。

```typescript
export interface UploadTicket {
  // 上传地址，如 https://files.example.com/bucket
  url: string
  form: Record<string, string>
}

export async function uploadDirect(ticket: UploadTicket, file: File): Promise<string> {
  const body = new FormData()
  for (const [name, value] of Object.entries(ticket.form)) body.append(name, value)
  // file 必须是最后一个字段，它后面的字段会被忽略
  body.append('file', file)
  // 不要手动设置 Content-Type，浏览器会带上 multipart 的 boundary
  const res = await fetch(ticket.url, { method: 'POST', body })
  if (!res.ok) throw new Error(`上传失败（${res.status}）`)
  return ticket.form.key
}
```

用预签名 PUT 时：请求头必须与签名时一致。签名里包含 `Content-Type` 的，前端要发送完全相同的值，否则返回 `SignatureDoesNotMatch`。`fetch` 没有上传进度，需要进度条时用 `XMLHttpRequest` 的 `upload.onprogress`，或单独创建一个不带拦截器的 axios 实例。

## 本地磁盘存储的路径校验

```java
public static Path resolveSafely(Path baseDir, String key) {
    Path base = baseDir.toAbsolutePath().normalize();
    Path target = base.resolve(key).normalize();
    // 用 Path.startsWith 按目录层级比较；字符串比较会把 /data/files-other 误判为 /data/files 的子目录
    if (!target.startsWith(base) || target.equals(base)) {
        throw new IllegalArgumentException("非法文件路径");
    }
    return target;
}
```

`key` 是绝对路径时 `resolve` 会直接返回它，同样由上面的检查拦住。
