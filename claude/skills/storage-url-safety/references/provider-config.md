# 对象存储、反向代理与 CDN 配置

何时读：要开公开读、配跨域、反向代理、CDN 回源，或排查 403、404、`SignatureDoesNotMatch` 时。

命令和控制台选项会变，执行前对照厂商当前文档。改线上权限前先确认影响范围（见 ops-safety）。

## 公开读：只开放指定前缀

只允许读取，不允许列举。S3 和 MinIO 用 Bucket Policy：

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": { "AWS": ["*"] },
      "Action": ["s3:GetObject"],
      "Resource": ["arn:aws:s3:::app-files/public/*"]
    }
  ]
}
```

### MinIO

```bash
# 用上面的 JSON，权限最小
mc anonymous set-json policy.json myminio/app-files

# 快捷方式，设置后用 get-json 看实际授予了什么
mc anonymous set download myminio/app-files/public/
mc anonymous get-json myminio/app-files
```

- `download` 除了读取，还会授予 `s3:ListBucket`，匿名请求 `?prefix=public` 能列出全部文件名。不希望被列举就用上面的 JSON。
- 前缀末尾要带 `/`。写成 `public` 时资源是 `public*`，`public-backup/` 之类的目录也会一起公开。
- `mc admin policy attach ... readonly --user=xxx` 是给**某个登录用户**授权，与匿名访问无关，不能用来开放公开读。

### AWS S3

- 新建的 bucket 默认开启「阻止公开访问」，并禁用 ACL。只写 Bucket Policy 不生效，要先关闭对应的阻止项。
- 更推荐保持 bucket 私有，用 CloudFront 加 OAC 对外提供。

### 阿里云 OSS

```bash
# 整个 bucket 公共读，必须带 -b；不带时设置的是 Object 的 ACL
ossutil64 set-acl oss://app-files public-read -b

# 修改已有的、以 public/ 开头的 Object
ossutil64 set-acl oss://app-files/public/ public-read -r
```

- 第二条命令只处理执行时已存在的文件，之后上传的不会自动变成公共读。按前缀长期开放应使用 Bucket Policy 授权。
- 账号或 bucket 开启了「阻止公共访问」时，公共读 ACL 和公开的 Bucket Policy 都会被忽略。
- **用默认域名访问图片、HTML 会被强制下载**：新建的 bucket 用 `*.aliyuncs.com` 默认域名访问时，OSS 会加上 `x-oss-force-download` 和 `Content-Disposition: attachment`，`<img>` 能显示，但在新标签页打开会变成下载。适用的地域和文件类型以官方说明为准。需要在线预览就绑定自定义域名。

其他厂商（腾讯云 COS、华为云 OBS、七牛 Kodo）同样有默认域名限制和公共访问开关，上线前先查。

## 跨域（直传必需）

浏览器直传需要在 bucket 上配置 CORS，以 S3 格式为例：

```json
[
  {
    "AllowedOrigins": ["https://admin.example.com"],
    "AllowedMethods": ["GET", "PUT", "POST"],
    "AllowedHeaders": ["*"],
    "ExposeHeaders": ["ETag"],
    "MaxAgeSeconds": 3600
  }
]
```

- `AllowedOrigins` 写具体域名，不写 `*`。
- 分片上传要读取响应里的 `ETag`，必须在 `ExposeHeaders` 里暴露。
- 签名错误、过期返回的响应往往不带 CORS 头，浏览器只显示跨域错误。先用 curl 看真实响应，再判断是不是 CORS 配置问题。
- 开源版 MinIO 不支持按 bucket 配置 CORS，用服务端的 `MINIO_API_CORS_ALLOW_ORIGIN`，或在反向代理上处理。

## MinIO 反向代理

Host 参与签名计算，代理必须原样传递：

```nginx
server {
    listen 443 ssl;
    server_name files.example.com;

    # 默认 1m，不改的话大文件返回 413
    client_max_body_size 0;
    # 流式转发，不在代理上缓存整个文件
    proxy_buffering off;
    proxy_request_buffering off;

    location / {
        # 用 $http_host 保留端口；写成 $host 时非标准端口会丢失，导致签名不一致
        proxy_set_header Host $http_host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_pass http://minio:9000;
    }
}
```

- 给 MinIO 单独的域名，不要挂在 `/minio/` 这种子路径下：路径也参与签名，改写后必然失败，SDK 也不接受带路径的 endpoint。
- 管理控制台用另一个域名或只对内网开放，不与文件域名共用。
- 不要在 `location` 里改写或追加查询参数。

## CDN 回源

CDN 返回 403 或 404 时，依次检查：

| 配置 | 要求 | 配错的表现 |
|---|---|---|
| 回源 Host | 源站能识别的域名。默认常是加速域名，源站不认识 | 404 或返回了别的站点 |
| 回源协议和端口 | 与源站一致。经过公网时用 HTTPS | 502、超时 |
| 回源路径 | 路径风格的源站（MinIO）要补上 bucket：`/app-files${uri}` | 404 NoSuchBucket |
| 源站权限 | 公开读，或在 CDN 上开启「私有 bucket 回源」授权 | 403 |
| 缓存参数 | 预签名 URL 不要走忽略查询参数的缓存，否则过期或越权请求也能命中 | 无权用户拿到文件 |
| 跨域响应头 | 缓存键包含 `Origin`，或在 CDN 上统一添加 CORS 头 | 时好时坏的跨域错误 |

以源站为 MinIO、对外域名 `cdn.example.com` 为例：

```
源站类型:   自有源
源站地址:   files.example.com:443
回源协议:   HTTPS
回源 Host:  files.example.com
回源路径:   /app-files${uri}
```

源站是同一家云的对象存储时，直接选「对象存储源站」，由控制台填写 Host 和授权，不用补 bucket 路径。

排查方法：先用 curl 直接请求源站，确认源站正常，再请求 CDN，对比状态码和 `X-Cache` 类响应头。CDN 通常也会缓存 404 和 403，修好源站后要刷新缓存。

## 生命周期规则

- `tmp/` 前缀：1 天后删除。
- 导出结果前缀：按保留期删除，与任务表的清理周期一致。
- 未完成的分片上传：7 天后中止。它们不在文件列表里显示，但会计费。
- 开启了版本控制的 bucket，删除只是加标记，要另外配置历史版本的过期规则。
