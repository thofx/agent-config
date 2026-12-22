# HTTP 下载、前端接收、导入与解压

何时读：要写下载接口、前端 blob 下载、Excel/CSV 导入或解压上传的压缩包时。

## 下载接口：先生成文件再发送（Spring MVC）

Spring Boot 3 把 `javax.servlet` 换成 `jakarta.servlet`，其余相同。

```java
@GetMapping("/orders/export")
public void export(HttpServletResponse response) throws IOException {
    Path file = Files.createTempFile("export-", ".xlsx");
    try {
        // 权限、参数校验和生成都在写响应之前，失败时能正常返回错误
        exporter.export(reader, file);

        response.setContentType("application/vnd.openxmlformats-officedocument.spreadsheetml.sheet");
        response.setHeader(HttpHeaders.CONTENT_DISPOSITION, ContentDisposition.attachment()
                .filename("订单.xlsx", StandardCharsets.UTF_8).build().toString());
        // 前后端跨域时，前端默认读不到这个头
        response.setHeader(HttpHeaders.ACCESS_CONTROL_EXPOSE_HEADERS, HttpHeaders.CONTENT_DISPOSITION);
        response.setContentLengthLong(Files.size(file));
        Files.copy(file, response.getOutputStream());
    } finally {
        Files.deleteIfExists(file);
    }
}
```

- `ContentDisposition.attachment()` 需要 Spring 5.3+，更早版本用 `ContentDisposition.builder("attachment")`。
- 不用 Spring 时手工编码：`URLEncoder.encode(name, "UTF-8").replace("+", "%20")`，拼成 `attachment; filename*=UTF-8''...`。漏掉替换，空格会显示成加号。
- 文件名来自用户输入时去掉 `\ / : * ? " < > |` 和控制字符。

## 必须直接写响应流时

```java
public void stream(HttpServletResponse response, StreamWriter writer) throws IOException {
    response.setContentType("text/csv;charset=UTF-8");
    try {
        writer.writeTo(response.getOutputStream());
    } catch (IOException | RuntimeException e) {
        if (!response.isCommitted()) {
            // 清掉已写入缓冲区的内容和响应头，让全局异常处理返回正常的错误
            response.reset();
        }
        // 已提交时也必须抛出：容器会异常中断连接，客户端才知道文件不完整
        throw e;
    }
}
```

`StreamingResponseBody` 在另一个线程里执行，租户等 `ThreadLocal` 上下文要另外传递，且受 `spring.mvc.async.request-timeout` 限制。

## 前端接收 blob

```typescript
import type { AxiosResponse } from 'axios'

export async function saveBlobResponse(res: AxiosResponse<Blob>, fallbackName: string): Promise<void> {
  // responseType 为 blob 时，错误 JSON 也会被包成 Blob
  if (res.data.type.includes('application/json')) {
    const body = JSON.parse(await res.data.text()) as { message?: string }
    throw new Error(body.message ?? '导出失败')
  }
  const url = URL.createObjectURL(res.data)
  const a = document.createElement('a')
  a.href = url
  a.download = parseFilename(res.headers['content-disposition']) ?? fallbackName
  a.click()
  // 立即释放在部分浏览器里会中断下载
  setTimeout(() => URL.revokeObjectURL(url), 10_000)
}

export function parseFilename(header: unknown): string | null {
  if (typeof header !== 'string') return null
  const encoded = /filename\*=UTF-8''([^;]+)/i.exec(header)?.[1]
  if (encoded) return decodeURIComponent(encoded)
  return /filename="?([^";]+)"?/i.exec(header)?.[1] ?? null
}
```

- 封装好的 axios 拦截器通常直接返回 `body.data`，blob 请求要绕过，否则拿到 undefined。
- 标准状态码风格的项目，4xx 时 `error.response.data` 同样是 Blob，要用同样的办法读出 message。
- 大文件不要用 blob，整个文件会进浏览器内存。改成拿短时效链接后由浏览器直接下载。

## Excel 导入：行数上限与逐行错误（EasyExcel）

```java
public class OrderImportListener extends AnalysisEventListener<Map<Integer, String>> {

    private static final int MAX_ROWS = 5000;
    private static final int MAX_ERRORS = 100;

    private final List<OrderRow> rows = new ArrayList<>();
    private final List<String> errors = new ArrayList<>();
    private int count;

    @Override
    public void invoke(Map<Integer, String> cells, AnalysisContext context) {
        // 边读边判断，超过上限立即停止，不等整个文件读完
        if (++count > MAX_ROWS) {
            throw new BusinessException("单次最多导入 " + MAX_ROWS + " 行，请拆分后再导入");
        }
        // getRowIndex 从 0 开始且包含表头，加 1 才是用户在 Excel 里看到的行号
        int rowNo = context.readRowHolder().getRowIndex() + 1;
        String orderNo = trim(cells.get(0));
        if (orderNo.isEmpty()) {
            addError(rowNo, "订单号不能为空");
            return;
        }
        BigDecimal amount;
        try {
            amount = new BigDecimal(trim(cells.get(1)));
        } catch (NumberFormatException e) {
            addError(rowNo, "金额不是有效数字：" + trim(cells.get(1)));
            return;
        }
        rows.add(new OrderRow(0L, orderNo, amount));
    }

    @Override
    public void doAfterAllAnalysed(AnalysisContext context) {
        // 文件内重复、与数据库冲突的检查放在这里批量做
    }

    private void addError(int rowNo, String reason) {
        if (errors.size() < MAX_ERRORS) {
            errors.add("第 " + rowNo + " 行：" + reason);
        }
    }

    private static String trim(String s) {
        return s == null ? "" : s.trim();
    }

    public List<OrderRow> getRows() {
        return rows;
    }

    public List<String> getErrors() {
        return errors;
    }
}
```

- 监听器抛出的业务异常会原样传给调用方（EasyExcel 3.3.4 实测），可以直接交给全局异常处理。
- 数据多时不要攒在 `rows` 里，按批写入，或先入临时表再统一校验。
- 按列序读取时要校验表头，用户调换列顺序会导致整列错位而不报错。

## CSV 导入编码

国内用户用 Excel 另存的 CSV 往往是 GBK。先严格按 UTF-8 解码，失败再用 GB18030：

```java
public static Charset detectCsvCharset(byte[] content) {
    try {
        StandardCharsets.UTF_8.newDecoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT)
                .decode(ByteBuffer.wrap(content));
        return StandardCharsets.UTF_8;
    } catch (CharacterCodingException e) {
        return Charset.forName("GB18030");
    }
}
```

要传入完整内容。只取文件头几 KB 判断，可能从汉字中间截断而误判。读取时还要去掉开头的 `\uFEFF`，否则第一列的列名匹配不上。

## 安全解压

```java
public final class SafeUnzip {

    private static final int MAX_ENTRIES = 1000;
    private static final long MAX_TOTAL_BYTES = 500L * 1024 * 1024;

    private SafeUnzip() {
    }

    public static void unzip(InputStream in, Path targetDir) throws IOException {
        Path root = targetDir.toAbsolutePath().normalize();
        long total = 0;
        int entries = 0;
        byte[] buffer = new byte[8192];
        try (ZipInputStream zip = new ZipInputStream(in)) {
            ZipEntry entry;
            while ((entry = zip.getNextEntry()) != null) {
                if (++entries > MAX_ENTRIES) {
                    throw new IOException("压缩包内文件过多");
                }
                // 条目名可能是 ../../etc/x，必须校验解析后的路径
                Path target = root.resolve(entry.getName()).normalize();
                if (!target.startsWith(root)) {
                    throw new IOException("压缩包包含非法路径");
                }
                if (entry.isDirectory()) {
                    Files.createDirectories(target);
                    continue;
                }
                Files.createDirectories(target.getParent());
                try (OutputStream out = Files.newOutputStream(target)) {
                    int n;
                    while ((n = zip.read(buffer)) > 0) {
                        // 按实际解压出的字节累计，不信任 entry.getSize()
                        total += n;
                        if (total > MAX_TOTAL_BYTES) {
                            throw new IOException("解压后的内容过大");
                        }
                        out.write(buffer, 0, n);
                    }
                }
            }
        }
    }
}
```

- 解压到独立的空目录，失败时整个删除。
- Windows 上打包的 zip 文件名可能是 GBK 编码，用 `new ZipInputStream(in, Charset.forName("GBK"))`。
- 嵌套的压缩包不要自动继续解压。
