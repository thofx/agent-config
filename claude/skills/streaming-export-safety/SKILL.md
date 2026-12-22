---
name: streaming-export-safety
description: 编写或修改 Excel/CSV/JSON/PDF 导出、文件下载、批量序列化、Excel 导入与压缩包解压时使用（EasyExcel、POI、openpyxl、excelize、ExcelJS、iText、PDFBox 等）。防止 OOM、临时文件残留、文件损坏却返回成功、漏数据、公式注入和 HTTP 超时。
---

# 流式导出与大文件安全

项目自身规范优先于本技能，动手前先看项目用的库、版本和现有写法。有公共导出组件就复用。

## 1. 决策

| 数据量 | 写文件 | 执行方式 |
|---|---|---|
| ≤ 1 万行且 ≤ 5 MB | 内存构建可以 | 同步 |
| 1 万 ~ 10 万行 | 用流式 API | 能稳定在 10 秒内可同步，否则异步 |
| > 10 万行或 > 50 MB | 必须流式 | 必须异步（见 async-task-pattern） |
| 上限不确定 | 必须流式 + 行数上限 | 按最坏情况设计 |

以上为经验值。列数多、并发导出多时相应降低。XSSF 对象占用的内存通常是文件大小的几十倍。

流式要**全链路**成立：数据库读取、对象转换、写文件、上传任何一段把全部数据放进内存，其他段的流式都白做。最常见的是 `List<Order> all = repo.findAll()` 之后再用流式 API 写。

## 2. 嗅探信号

看到以下写法立即检查数据量：

- `new XSSFWorkbook()` 或 `HSSFWorkbook` 加循环 `createRow`
- `EasyExcel.write(...).doWrite(data)`，`data` 是全量列表
- `openpyxl.Workbook()` 没带 `write_only=True`；`pandas.DataFrame.to_excel`
- `excelize.NewFile()` 加循环 `SetCellValue`；`new ExcelJS.Workbook()`
- `readAllLines`、`readlines()`、`StringBuilder` 拼整个文件
- `writeValueAsString(整个列表)`、`json.Marshal(整个切片)`
- `ByteArrayOutputStream`、`byte[]`、`ResponseEntity<byte[]>` 承载导出文件
- 导出接口接收 `pageSize`，且没有上限

## 3. 数据读取

- **不要用深度 offset 分页**：越往后越慢，导出期间有新增或删除时会重复或漏行。用主键游标：`WHERE id > :lastId ORDER BY id LIMIT 1000`。要按时间排序就用 `(created_at, id)` 组合游标。
- 必须复用列表的页码分页时，排序末尾补唯一键；取满总数就停，不要靠「下一页为空」判断。分页插件开启了「页码越界回到末页」（如 PageHelper 的 `reasonable`）时，多取一页会重复导出末页，甚至死循环。
- JPA 在一个事务里分页读取，实体会一直留在持久化上下文里，每批之后 `entityManager.clear()`，或查 DTO 投影。`Page` 每页都会多执行一次 count，用 `Slice` 或 `List`。
- 关联数据按批查，不要逐行查（见 query-performance-safety）。
- 数据库游标读取的生效条件：

| 数据库 | 条件 |
|---|---|
| PostgreSQL | `autoCommit=false`（在事务里）且 `fetchSize > 0`。自动提交时 `fetchSize` 被忽略，全部结果进内存 |
| MySQL | `fetchSize = Integer.MIN_VALUE` 逐行流式，或连接参数 `useCursorFetch=true` 加 `fetchSize > 0` |
| MyBatis `Cursor` | 还必须在事务内用完，否则遍历时报游标已关闭 |

游标会占住连接和事务直到导出结束。PostgreSQL 的长事务会妨碍清理旧版本数据；MySQL 流式读取时，同一连接不能执行其他 SQL。默认优先用主键分批。

## 4. Excel

### 硬限制

| 限制 | 值 | 超出时 |
|---|---|---|
| 单 sheet 行数（xlsx） | 1048576，含表头 | POI 抛异常。要拆 sheet 或拆文件打 zip |
| 单元格文本 | 32767 字符 | POI 和 EasyExcel 抛异常。截断要让用户知道，不能静默 |
| 数字精度 | 15 位有效数字 | **订单号、身份证、雪花 ID 写成数字会丢末尾几位**，必须写成文本 |
| sheet 名 | 31 字符，不含 `[ ] : * ? / \`，首尾不能是单引号 | 抛异常。截断后要再去重，且不区分大小写 |
| 单元格样式 | xlsx 64000 个 | 样式在循环外创建，循环里 `createCellStyle` 很快用尽 |

### POI SXSSF

- 只保留窗口内的行，已写出的行不能再读、不能改。
- **必须清理临时文件**：POI 5.3.0 之前 `close()` 不删除临时文件，try-with-resources 也不够，要在 `finally` 里调用 `dispose()`；5.3.0 起 `close()` 会一并清理。
- `autoSizeColumn` 要先 `trackAllColumnsForAutoSizing()`，且只统计窗口内的行、开销大。大文件用固定列宽。
- 不支持 `cloneSheet`；公式只能对窗口内的行求值，写公式后设置 `setForceFormulaRecalculation(true)`，由 Excel 打开时计算。
- 临时文件写在 `java.io.tmpdir`。容器里 `/tmp` 可能很小，或本身就是内存。用 `setCompressTempFiles(true)` 换取空间。

### EasyExcel

- 写入本身是流式的，但 `doWrite(全量列表)` 仍要先把数据放进内存。
- **`doWrite(Supplier)` 只调用一次 Supplier**，不会循环取数。在里面写「取下一页」只会导出第一页，且不报错。分批必须用 `ExcelWriter` 多次 `write`：

```java
try (ExcelWriter writer = EasyExcel.write(file, OrderRow.class).build()) {
    WriteSheet sheet = EasyExcel.writerSheet("订单").build();
    long lastId = 0;
    List<OrderRow> batch;
    // 先写一次空数据，保证没有数据时也有表头
    writer.write(Collections.emptyList(), sheet);
    while (!(batch = orderMapper.selectAfter(lastId, BATCH_SIZE)).isEmpty()) {
        writer.write(batch, sheet);
        lastId = batch.get(batch.size() - 1).getId();
    }
}
```

- `Long` 默认写成数字，超过 15 位的 ID 要用字符串字段或自定义转换器。
- 写入 `ZipOutputStream` 等外层流时要 `autoCloseStream(false)`，否则写完第一个文件就把整个流关了。
- 项目状态：EasyExcel 已停止更新，仓库归档，后续由 Apache Fesod（原 FastExcel）延续。已有项目可以继续用，新项目选型时考虑 Fesod 或直接用 POI。换库前先征得同意。
- 报 `NoClassDefFoundError: org/apache/commons/io/...` 时，通常是其他依赖把 `commons-compress` 升到新版，而 `commons-io` 还是旧版，两者要一起对齐。

### 其他语言

| 语言 | 流式 API | 关键点 |
|---|---|---|
| Python | `openpyxl.Workbook(write_only=True)` | 只能 `ws.append()`，不能回写 |
| Python | `load_workbook(read_only=True)` | 读大文件用它。`pandas.read_excel` 没有 `chunksize` 参数，会全量加载 |
| Go | excelize `NewStreamWriter` | 行号必须递增；结束要 `Flush()`，否则没有数据 |
| Node.js | `ExcelJS.stream.xlsx.WorkbookWriter` | 每行 `commit()`，最后 `await workbook.commit()` |

## 5. CSV

- 用 CSV 库写，不要自己拼逗号：字段含逗号、引号、换行时会错列。读取同理，按行 `readLine` 会把带换行的字段拆断。
- **编码**：Excel 打开无 BOM 的 UTF-8 中文会乱码，给人看的 CSV 在开头写 `\uFEFF`；给程序读的不要写。Java 显式指定 UTF-8，`new FileWriter(path)` 在 Java 17 及以前用系统默认编码。
- **公式注入**：用户填写的文本以 `=`、`+`、`-`、`@`、Tab、回车开头时，Excel 会当公式执行。给这类**文本列**加前缀单引号；数字列不处理，否则负数会变成文本。xlsx 用 POI、EasyExcel、excelize、ExcelJS 以字符串写入时不会执行；**openpyxl 和 pandas 例外**，以 `=` 开头的字符串会被写成真正的公式，要强制为文本。
- 长数字在 Excel 里打开会变成科学计数法。给人看的场景优先导出 xlsx。
- Go 的 `csv.Writer` 必须 `Flush()` 后再检查 `Error()`。写成 `defer w.Flush()` 加 `return w.Error()` 会漏掉最后一次写入的错误。

## 6. JSON

- 用 `JsonGenerator`（Java）、`json.NewEncoder`（Go）逐条写，不要先生成整个字符串。
- 数据量大时选 JSONL（每行一个对象）：可以逐行解析，中断后也能识别到哪一行。
- 标准 JSON 数组中途失败，文件就无法解析。先写临时文件，成功后再改名。

## 7. PDF

- **中文**：iText、OpenPDF、ReportLab、gofpdf、PDFKit、PDFBox 的内置字体都不含中文，结果是空白、方块、乱码或直接报错。必须嵌入中文字体文件，并在容器里确认字体存在。生成后要打开看一眼，不能只看接口成功。
- 流式能力差别很大：

| 库 | 内存表现 |
|---|---|
| iText 7+（AGPL 或商业授权） | `Document` 默认 `immediateFlush=true`，写满的页会释放。大表格要用 `new Table(widths, true)`，先 `add` 再分批 `flush()`，最后 `complete()` |
| OpenPDF（LGPL/MPL） | 边写边输出。大表格用 `setComplete(false)` 分批 `add` |
| PDFBox | 整个文档留在内存。可用 `MemoryUsageSetting.setupTempFileOnly()`（2.x）把流数据放到临时文件 |
| ReportLab | `showPage()` 结束当前页，`save()` **只在最后调用一次**；页面内容保存在内存里直到 `save()` |
| gofpdf / fpdf（Go） | 输出前全部在内存。原 `jung-kurt/gofpdf` 已归档，用 `go-pdf/fpdf` |
| PDFKit（Node.js） | `pipe` 后边写边输出，`bufferPages` 保持默认的 `false` |

- 对 `PdfWriter` 调用 `flush()` 只刷新输出流，不会释放页面对象。
- 几千页以上的 PDF 没有人会看。先确认需求，能改成 Excel 或按月拆分就不要硬做。
- 用 HTML 转 PDF 时，要限制模板里的外部地址，用户内容要转义，否则可以读取内网资源。

## 8. 写到 HTTP 响应

直接边查边写响应流时，中途出错的后果（Spring Boot 2.7 + Tomcat 9 实测）：

| 情况 | 客户端看到 |
|---|---|
| 响应未提交，直接抛异常 | HTTP 200，文件内容后面**追加了一段错误 JSON** |
| 响应已提交，抛出异常 | 连接被异常中断，浏览器提示下载失败 |
| 响应已提交，异常被 catch 掉 | HTTP 200 正常结束，**文件不完整但显示下载成功** |

做法：

- **优先先写临时文件，成功后再发送**，并设置 `Content-Length`。权限、参数、必填字段校验都在写响应之前做完。
- 必须直接写响应时：未提交就 `response.reset()` 后返回错误；已提交就让异常继续抛出，不要吞掉。`reset()` 会清掉 CORS 等响应头。
- 前端用 `responseType: 'blob'` 时，业务错误也会变成 Blob。下载前要检查类型，是 JSON 就读出来提示，否则用户会得到一个打不开的 xlsx。
- 文件名用 `filename*=UTF-8''` 编码；跨域时要暴露 `Content-Disposition` 响应头，前端才能读到。
- 用户取消下载会抛 `ClientAbortException`，按普通情况记录，不要告警。

代码见 `references/http-and-import.md`。

## 9. 内容正确性

- 给下游系统导入的文件，生成前校验必填字段，缺失时列出业务 ID 并整体失败，见 api-design-safety 的完整性校验。
- 实际写入行数与预期总数不一致要处理：差异来自并发变动可以记日志，明显偏少要判失败。
- 某一列全部为空，通常是导出 DTO 字段名与来源对不上。字段映射加一条测试：来源字段全部填值，导出对象不应有空字段。
- 导出内容与页面一致：枚举显示文案、时间带业务时区、金额精度。敏感字段沿用页面的脱敏规则。
- 空数据也要输出表头，不要返回 0 字节文件。

## 10. 权限与资源

- 导出接口的权限、租户过滤、数据范围必须与列表一致，最好复用同一个查询。导出往往是绕过分页一次拿走全部数据的口子，要记审计日志。
- 前端传列名时，后端按白名单过滤，不能按任意字段反射取值。
- 设行数上限，先 count 再拦截，提示用户缩小范围。
- 同一用户的同一导出同时只允许一个，线程池独立有界。
- 临时文件放在每个任务独立的目录里，`finally` 删除；启动时清理超龄残留。不要用用户给的文件名拼临时路径。
- 结果上传对象存储，按 key 保存，下载时现签短时效链接（见 storage-url-safety）。设置结果保留期并自动清理。

## 11. 导入与解压

- 先限制文件大小，再限制行数。逐行读取时超过上限立即停止，不要读完再判断。
- 逐行收集错误，返回「第几行、哪一列、什么原因」，行号用用户在 Excel 里看到的行号。错误数量设上限。
- 事先说明是「全部成功才导入」还是「跳过错误行」，两种不要混用。
- 不要把转换失败静默变成 null，要报给用户。
- xlsx 本身就是 zip，同样有压缩炸弹风险。POI 报 `Zip bomb detected` 时，不要用 `ZipSecureFile.setMinInflateRatio(0)` 关掉检查，它是全局设置。
- 解压要限制条目数和**实际解压出的字节数**，不信任条目声明的大小；校验每个条目的目标路径没有跳出目录。

示例见 `references/http-and-import.md`。

## 检查清单

- [ ] 从查询到上传全链路没有全量加载
- [ ] 分批读取用主键游标或稳定排序，用大于一页的数据测过，行数对得上
- [ ] 有行数上限；超过同步阈值的改为异步任务
- [ ] 临时文件在 `finally` / `defer` / `with` 中删除，SXSSF 已 `dispose()`；容器临时目录空间足够
- [ ] 流式 API 已 `Flush` / `commit` / `finish`，错误有检查
- [ ] 长数字以文本写入；CSV 有 BOM 且处理了公式注入；PDF 中文正常
- [ ] 中途出错时用户得到明确失败，而不是不完整的文件
- [ ] 必填字段已校验，没有整列为空
- [ ] 权限、租户、脱敏与列表一致

各语言完整示例（Excel、CSV、JSON、PDF、异步任务）见 `references/multi-lang-examples.md`。
