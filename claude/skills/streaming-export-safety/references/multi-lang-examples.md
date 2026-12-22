# 流式导出多语言示例

何时读：要写某种语言、某种格式的导出实现时，只看对应小节。

目录：Excel（Java POI / Java EasyExcel / Python / Go / Node.js）、CSV、JSON、PDF、异步任务化。

所有示例都按主键游标分批取数，不用 `findAll(PageRequest.of(page++, 1000))` 这种 offset 分页。约定的取数接口：

```java
public interface OrderReader {

    // SELECT id, order_no, amount FROM orders WHERE id > #{lastId} AND <权限与筛选条件> ORDER BY id LIMIT #{size}
    List<OrderRow> nextBatch(long lastId, int size);
}
```

其他语言里同样约定 `next_batch(last_id, size)`。`OrderRow` 有 `id`、`orderNo`、`amount` 三个字段。

---

## Excel

### Java：Apache POI SXSSF

```java
public class PoiOrderExporter {

    private static final int BATCH_SIZE = 1000;

    // 单 sheet 上限 1048576 行，减去表头
    private static final int MAX_DATA_ROWS = 1_048_575;

    public long export(OrderReader reader, Path target) throws IOException {
        SXSSFWorkbook wb = new SXSSFWorkbook(100);
        try {
            wb.setCompressTempFiles(true);
            // 样式在循环外创建并复用
            CellStyle moneyStyle = wb.createCellStyle();
            moneyStyle.setDataFormat(wb.createDataFormat().getFormat("0.00"));

            Sheet sheet = null;
            int rowIndex = 0;
            long written = 0;
            long lastId = 0;
            List<OrderRow> batch;
            while (!(batch = reader.nextBatch(lastId, BATCH_SIZE)).isEmpty()) {
                for (OrderRow order : batch) {
                    if (sheet == null || rowIndex > MAX_DATA_ROWS) {
                        sheet = newSheet(wb);
                        rowIndex = 1;
                    }
                    Row row = sheet.createRow(rowIndex++);
                    // 长数字用文本，写成数字会丢失 15 位之后的精度
                    row.createCell(0).setCellValue(String.valueOf(order.getId()));
                    row.createCell(1).setCellValue(order.getOrderNo());
                    Cell amount = row.createCell(2);
                    amount.setCellValue(order.getAmount().doubleValue());
                    amount.setCellStyle(moneyStyle);
                    written++;
                }
                lastId = batch.get(batch.size() - 1).getId();
            }
            if (sheet == null) {
                // 没有数据也输出表头
                newSheet(wb);
            }
            try (OutputStream os = Files.newOutputStream(target)) {
                wb.write(os);
            }
            return written;
        } finally {
            // POI 5.3.0 之前 close() 不删除临时文件，必须 dispose()
            wb.dispose();
            wb.close();
        }
    }

    private Sheet newSheet(SXSSFWorkbook wb) {
        Sheet sheet = wb.createSheet("订单" + (wb.getNumberOfSheets() + 1));
        Row header = sheet.createRow(0);
        header.createCell(0).setCellValue("ID");
        header.createCell(1).setCellValue("订单号");
        header.createCell(2).setCellValue("金额");
        sheet.setColumnWidth(0, 22 * 256);
        sheet.setColumnWidth(1, 24 * 256);
        return sheet;
    }
}
```

### Java：EasyExcel

Fesod / FastExcel 的 API 基本相同，包名不同。

```java
public class EasyExcelOrderExporter {

    private static final int BATCH_SIZE = 1000;

    public void export(OrderReader reader, File target) {
        try (ExcelWriter writer = EasyExcel.write(target, OrderExcelRow.class)
                .registerWriteHandler(new LongestMatchColumnWidthStyleStrategy())
                .build()) {
            WriteSheet sheet = EasyExcel.writerSheet("订单").build();
            // 先写空数据，保证没有数据时也有表头
            writer.write(Collections.emptyList(), sheet);
            long lastId = 0;
            List<OrderRow> batch;
            while (!(batch = reader.nextBatch(lastId, BATCH_SIZE)).isEmpty()) {
                writer.write(batch.stream().map(OrderExcelRow::from).collect(Collectors.toList()), sheet);
                lastId = batch.get(batch.size() - 1).getId();
            }
        }
    }
}
```

```java
public class OrderExcelRow {

    // 用 String，避免 Long 写成数字后丢精度
    @ExcelProperty("ID")
    private String id;

    @ExcelProperty("订单号")
    private String orderNo;

    @ExcelProperty("金额")
    private BigDecimal amount;

    public static OrderExcelRow from(OrderRow row) {
        OrderExcelRow r = new OrderExcelRow();
        r.id = String.valueOf(row.getId());
        r.orderNo = row.getOrderNo();
        r.amount = row.getAmount();
        return r;
    }

    public String getId() {
        return id;
    }

    public String getOrderNo() {
        return orderNo;
    }

    public BigDecimal getAmount() {
        return amount;
    }
}
```

错误写法，只会导出第一页：

```java
// doWrite(Supplier) 只调用一次 Supplier
EasyExcel.write(target, OrderExcelRow.class).sheet().doWrite(() -> loadPage(pageNo++));
```

### Python：openpyxl

```python
from openpyxl import Workbook
from openpyxl.cell import WriteOnlyCell


def text_cell(ws, value: str | None) -> WriteOnlyCell:
    # openpyxl 会把以 = 开头的字符串当成公式写入，用户输入必须强制为文本
    cell = WriteOnlyCell(ws, value=value)
    cell.data_type = "s"
    return cell


def export_xlsx(reader, path: str) -> int:
    wb = Workbook(write_only=True)
    ws = wb.create_sheet("订单")
    ws.append(["ID", "订单号", "金额"])

    written = 0
    last_id = 0
    while batch := reader.next_batch(last_id, 1000):
        for o in batch:
            # ID 用字符串，超过 15 位的数字在 Excel 里会丢精度
            ws.append([str(o.id), text_cell(ws, o.order_no), o.amount])
        written += len(batch)
        last_id = batch[-1].id

    wb.save(path)
    return written
```

- `write_only` 模式没有 `ws.cell()`，只能 `append`；一个工作簿只能 `save` 一次。
- `Decimal` 可以直接写入，不必转 `float`。

### Python：pandas

`ExcelWriter` 配 openpyxl 时整个工作簿都在内存里，**不是流式**，只适合数据量不大又已经有 DataFrame 的场景。以 `=` 开头的字符串同样会被写成公式，含用户输入的列要先处理。

```python
import pandas as pd


def export_with_pandas(reader, path: str) -> None:
    with pd.ExcelWriter(path, engine="openpyxl") as writer:
        start_row = 0
        last_id = 0
        while batch := reader.next_batch(last_id, 10000):
            df = pd.DataFrame([{"ID": str(o.id), "金额": o.amount} for o in batch])
            is_first = start_row == 0
            df.to_excel(writer, sheet_name="订单", startrow=start_row, header=is_first, index=False)
            # 第一批多占一行表头，漏加会让第二批覆盖第一批的最后一行
            start_row += len(df) + (1 if is_first else 0)
            last_id = batch[-1].id
```

### Go：excelize StreamWriter

```go
func ExportXLSX(r OrderReader, path string) (err error) {
	f := excelize.NewFile()
	defer func() {
		// Close 会清理 excelize 的临时文件
		if cerr := f.Close(); err == nil {
			err = cerr
		}
	}()

	sw, err := f.NewStreamWriter("Sheet1")
	if err != nil {
		return err
	}
	// 列宽必须在写第一行之前设置
	if err := sw.SetColWidth(1, 2, 24); err != nil {
		return err
	}
	if err := sw.SetRow("A1", []any{"ID", "订单号", "金额"}); err != nil {
		return err
	}

	rowNum := 2
	var lastID int64
	for {
		batch, err := r.NextBatch(lastID, 1000)
		if err != nil {
			return err
		}
		if len(batch) == 0 {
			break
		}
		for _, o := range batch {
			cell, err := excelize.CoordinatesToCellName(1, rowNum)
			if err != nil {
				return err
			}
			// ID 转成字符串，避免丢精度
			if err := sw.SetRow(cell, []any{strconv.FormatInt(o.ID, 10), o.OrderNo, o.Amount}); err != nil {
				return err
			}
			rowNum++
		}
		lastID = batch[len(batch)-1].ID
	}

	// 漏掉 Flush 会得到没有数据的文件
	if err := sw.Flush(); err != nil {
		return err
	}
	return f.SaveAs(path)
}
```

### Node.js：ExcelJS

```typescript
import ExcelJS from 'exceljs'

export async function exportXlsx(orders: AsyncIterable<OrderRow>, filename: string): Promise<void> {
  const workbook = new ExcelJS.stream.xlsx.WorkbookWriter({ filename, useStyles: true })
  const sheet = workbook.addWorksheet('订单')
  sheet.addRow(['ID', '订单号', '金额']).commit()
  for await (const o of orders) {
    // commit 之后该行从内存释放，不能再改
    sheet.addRow([o.id, o.orderNo, Number(o.amount)]).commit()
  }
  sheet.commit()
  await workbook.commit()
}
```

取数用异步生成器：

```typescript
export async function* readOrders(
  nextBatch: (lastId: string, size: number) => Promise<OrderRow[]>,
): AsyncGenerator<OrderRow> {
  let lastId = '0'
  for (;;) {
    const batch = await nextBatch(lastId, 1000)
    if (batch.length === 0) return
    yield* batch
    lastId = batch[batch.length - 1].id
  }
}
```

---

## CSV

公式注入的处理只用于**用户可填写的文本列**，手机号 `+86...` 这类也会被加上单引号，给程序读的文件不要做。

### Java：OpenCSV

```java
public class CsvOrderExporter {

    private static final int BATCH_SIZE = 1000;

    public void export(OrderReader reader, Path target) throws IOException {
        try (BufferedWriter out = Files.newBufferedWriter(target, StandardCharsets.UTF_8);
             CSVWriter writer = new CSVWriter(out)) {
            // BOM：让 Excel 按 UTF-8 打开；给程序读取的文件不要写
            out.write('\uFEFF');
            writer.writeNext(new String[]{"ID", "订单号", "金额"});
            long lastId = 0;
            List<OrderRow> batch;
            while (!(batch = reader.nextBatch(lastId, BATCH_SIZE)).isEmpty()) {
                for (OrderRow o : batch) {
                    writer.writeNext(new String[]{
                            String.valueOf(o.getId()),
                            escapeFormula(o.getOrderNo()),
                            o.getAmount().toPlainString()
                    });
                }
                lastId = batch.get(batch.size() - 1).getId();
            }
            // CSVWriter 会吞掉 IOException，磁盘写满也不抛，必须主动检查
            if (writer.checkError()) {
                throw new IOException("写入 CSV 失败", writer.getException());
            }
        }
    }

    static String escapeFormula(String value) {
        if (value == null || value.isEmpty()) {
            return "";
        }
        return "=+-@\t\r".indexOf(value.charAt(0)) >= 0 ? "'" + value : value;
    }
}
```

### Python：csv

```python
import csv

FORMULA_PREFIXES = ("=", "+", "-", "@", "\t", "\r")


def escape_formula(value: str | None) -> str:
    if not value:
        return ""
    return "'" + value if value.startswith(FORMULA_PREFIXES) else value


def export_csv(reader, path: str) -> None:
    # utf-8-sig 会写入 BOM；newline="" 避免 Windows 上多出空行
    with open(path, "w", newline="", encoding="utf-8-sig") as f:
        writer = csv.writer(f)
        writer.writerow(["ID", "订单号", "金额"])
        last_id = 0
        while batch := reader.next_batch(last_id, 10000):
            writer.writerows((o.id, escape_formula(o.order_no), o.amount) for o in batch)
            last_id = batch[-1].id
```

读大文件：`csv.reader(f)` 逐行迭代，或 `pandas.read_csv(path, chunksize=10000)`。

### Go：encoding/csv

```go
func ExportCSV(r OrderReader, path string) (err error) {
	f, err := os.Create(path)
	if err != nil {
		return err
	}
	defer func() {
		// 写文件时 Close 也可能报错（如磁盘写满）
		if cerr := f.Close(); err == nil {
			err = cerr
		}
	}()

	if _, err := f.WriteString("\uFEFF"); err != nil {
		return err
	}
	w := csv.NewWriter(f)
	if err := w.Write([]string{"ID", "订单号", "金额"}); err != nil {
		return err
	}
	var lastID int64
	for {
		batch, err := r.NextBatch(lastID, 1000)
		if err != nil {
			return err
		}
		if len(batch) == 0 {
			break
		}
		for _, o := range batch {
			row := []string{strconv.FormatInt(o.ID, 10), escapeFormula(o.OrderNo), o.Amount}
			if err := w.Write(row); err != nil {
				return err
			}
		}
		lastID = batch[len(batch)-1].ID
	}

	// 先 Flush 再看 Error；写成 defer w.Flush() 会漏掉最后一次写入的错误
	w.Flush()
	return w.Error()
}

func escapeFormula(s string) string {
	if s != "" && strings.ContainsRune("=+-@\t\r", rune(s[0])) {
		return "'" + s
	}
	return s
}
```

### Node.js：csv-stringify

```typescript
import { createWriteStream } from 'node:fs'
import { Readable } from 'node:stream'
import { pipeline } from 'node:stream/promises'
import { stringify } from 'csv-stringify'

export async function exportCsv(orders: AsyncIterable<OrderRow>, filename: string): Promise<void> {
  // pipeline 负责背压、错误传播和关闭流
  await pipeline(
    Readable.from(orders),
    stringify({
      bom: true,
      header: true,
      columns: [
        { key: 'id', header: 'ID' },
        { key: 'orderNo', header: '订单号' },
        { key: 'amount', header: '金额' },
      ],
      // 给以 = + - @ 等开头的字段加单引号；负数金额是字符串时也会被处理，要按列区分就自己转换
      escape_formulas: true,
    }),
    createWriteStream(filename),
  )
}
```

---

## JSON

### Java：Jackson JsonGenerator

```java
public class JsonOrderExporter {

    private static final int BATCH_SIZE = 1000;

    private final ObjectMapper mapper;

    public JsonOrderExporter(ObjectMapper mapper) {
        // 默认每写一个对象就 flush 一次底层流，关掉以减少 IO
        this.mapper = mapper.copy().disable(SerializationFeature.FLUSH_AFTER_WRITE_VALUE);
    }

    public void export(OrderReader reader, Path target) throws IOException {
        try (OutputStream os = Files.newOutputStream(target);
             JsonGenerator gen = mapper.getFactory().createGenerator(os, JsonEncoding.UTF8)) {
            gen.writeStartArray();
            long lastId = 0;
            List<OrderRow> batch;
            while (!(batch = reader.nextBatch(lastId, BATCH_SIZE)).isEmpty()) {
                for (OrderRow o : batch) {
                    mapper.writeValue(gen, o);
                }
                lastId = batch.get(batch.size() - 1).getId();
            }
            gen.writeEndArray();
        }
    }
}
```

`JsonGenerator` 默认在 `close()` 时自动补全未闭合的数组，中途抛异常也会留下一个**格式合法但内容不全**的文件。所以要写临时文件，成功后再改名或上传。

### Python：orjson 写 JSONL

```python
import orjson


def export_jsonl(reader, path: str) -> None:
    with open(path, "wb") as f:
        last_id = 0
        while batch := reader.next_batch(last_id, 10000):
            for o in batch:
                # orjson 不支持 Decimal，用 default=str 转成字符串
                f.write(orjson.dumps(o.to_dict(), default=str, option=orjson.OPT_APPEND_NEWLINE))
            last_id = batch[-1].id
```

读大 JSON 数组用 `ijson` 流式解析。

### Go：json.Encoder 写 JSONL

```go
func ExportJSONL(r OrderReader, path string) (err error) {
	f, err := os.Create(path)
	if err != nil {
		return err
	}
	defer func() {
		if cerr := f.Close(); err == nil {
			err = cerr
		}
	}()

	bw := bufio.NewWriter(f)
	// Encode 每次写一个对象并换行，天然是 JSONL
	enc := json.NewEncoder(bw)
	var lastID int64
	for {
		batch, err := r.NextBatch(lastID, 1000)
		if err != nil {
			return err
		}
		if len(batch) == 0 {
			break
		}
		for _, o := range batch {
			if err := enc.Encode(o); err != nil {
				return err
			}
		}
		lastID = batch[len(batch)-1].ID
	}
	return bw.Flush()
}
```

### Node.js：写 JSONL

`JSONStream` 多年没有维护，写 JSONL 用标准库即可。

```typescript
import { createWriteStream } from 'node:fs'
import { Readable } from 'node:stream'
import { pipeline } from 'node:stream/promises'

export async function exportJsonl(orders: AsyncIterable<OrderRow>, filename: string): Promise<void> {
  async function* lines() {
    for await (const o of orders) yield JSON.stringify(o) + '\n'
  }
  await pipeline(Readable.from(lines()), createWriteStream(filename))
}
```

---

## PDF

所有示例都要传入含中文的 TTF 字体文件路径。

### Java：iText 7+

AGPL 协议，闭源商用需要购买授权。

```java
public class ItextOrderExporter {

    private static final int BATCH_SIZE = 500;

    public void export(OrderReader reader, String target, String fontPath) throws IOException {
        PdfFont font = PdfFontFactory.createFont(fontPath, PdfEncodings.IDENTITY_H);
        try (Document doc = new Document(new PdfDocument(new PdfWriter(target)))) {
            doc.setFont(font);
            // 第二个参数 true 表示大表格模式：先 add 到文档，再分批 flush
            Table table = new Table(UnitValue.createPercentArray(new float[]{2, 3, 2}), true);
            table.addHeaderCell("ID");
            table.addHeaderCell("订单号");
            table.addHeaderCell("金额");
            doc.add(table);
            long lastId = 0;
            List<OrderRow> batch;
            while (!(batch = reader.nextBatch(lastId, BATCH_SIZE)).isEmpty()) {
                for (OrderRow o : batch) {
                    table.addCell(String.valueOf(o.getId()));
                    table.addCell(o.getOrderNo());
                    table.addCell(o.getAmount().toPlainString());
                }
                // 写出已有的行并释放内存
                table.flush();
                lastId = batch.get(batch.size() - 1).getId();
            }
            table.complete();
        }
    }
}
```

### Java：OpenPDF

LGPL/MPL 协议，不想引入 AGPL 时用它。

```java
public class OpenPdfOrderExporter {

    private static final int BATCH_SIZE = 500;

    public void export(OrderReader reader, Path target, String fontPath) throws IOException {
        Font font = new Font(BaseFont.createFont(fontPath, BaseFont.IDENTITY_H, BaseFont.EMBEDDED), 10);
        try (OutputStream os = Files.newOutputStream(target)) {
            Document doc = new Document(PageSize.A4);
            PdfWriter.getInstance(doc, os);
            doc.open();
            PdfPTable table = new PdfPTable(3);
            table.setHeaderRows(1);
            // 未完成状态下可以分批 add，已输出的行会被释放
            table.setComplete(false);
            addRow(table, font, "ID", "订单号", "金额");
            long lastId = 0;
            List<OrderRow> batch;
            while (!(batch = reader.nextBatch(lastId, BATCH_SIZE)).isEmpty()) {
                for (OrderRow o : batch) {
                    addRow(table, font, String.valueOf(o.getId()), o.getOrderNo(), o.getAmount().toPlainString());
                }
                doc.add(table);
                lastId = batch.get(batch.size() - 1).getId();
            }
            table.setComplete(true);
            doc.add(table);
            doc.close();
        }
    }

    private void addRow(PdfPTable table, Font font, String... values) {
        for (String v : values) {
            table.addCell(new Phrase(v, font));
        }
    }
}
```

### Java：PDFBox 2.x

没有流式写出，只能把流数据放到临时文件来减少内存：

```java
try (PDDocument doc = new PDDocument(MemoryUsageSetting.setupTempFileOnly())) {
    PDFont font = PDType0Font.load(doc, new File(fontPath));
    // 逐页添加内容
    doc.save(target);
}
```

PDFBox 3.x 改为传入 `IOUtils.createTempFileOnlyStreamCache()`。

### Python：ReportLab

```python
from reportlab.lib.pagesizes import A4
from reportlab.pdfbase import pdfmetrics
from reportlab.pdfbase.ttfonts import TTFont
from reportlab.pdfgen import canvas


def export_pdf(reader, path: str, font_path: str) -> None:
    # 默认的 Helvetica 没有中文，必须注册中文字体
    pdfmetrics.registerFont(TTFont("cn", font_path))
    c = canvas.Canvas(path, pagesize=A4)
    c.setFont("cn", 10)
    y = 800
    last_id = 0
    while batch := reader.next_batch(last_id, 1000):
        for o in batch:
            if y < 50:
                c.showPage()
                # showPage 之后字体会重置，要重新设置
                c.setFont("cn", 10)
                y = 800
            c.drawString(50, y, f"{o.id}  {o.order_no}  {o.amount}")
            y -= 20
        last_id = batch[-1].id
    # save 只在最后调用一次
    c.save()
```

页面内容在 `save()` 之前都在内存里，数据量很大时按页数拆成多个文件。

### Go：fpdf

```go
func ExportPDF(r OrderReader, path, fontPath string) error {
	// 最后一个参数是字体目录。留空时绝对路径会被当成相对路径，提示找不到文件
	pdf := fpdf.New("P", "mm", "A4", filepath.Dir(fontPath))
	// Arial 等内置字体没有中文
	pdf.AddUTF8Font("cn", "", filepath.Base(fontPath))
	pdf.SetFont("cn", "", 10)
	pdf.AddPage()

	var lastID int64
	for {
		batch, err := r.NextBatch(lastID, 1000)
		if err != nil {
			return err
		}
		if len(batch) == 0 {
			break
		}
		for _, o := range batch {
			// 到页底会自动分页
			pdf.CellFormat(0, 7, fmt.Sprintf("%d  %s  %s", o.ID, o.OrderNo, o.Amount), "", 1, "L", false, 0, "")
		}
		lastID = batch[len(batch)-1].ID
	}
	// 过程中的错误会累积到这里返回；输出前所有页都在内存里
	return pdf.OutputFileAndClose(path)
}
```

导入路径为 `github.com/go-pdf/fpdf`。

### Node.js：PDFKit

```typescript
import { createWriteStream } from 'node:fs'
import { once } from 'node:events'
import { finished } from 'node:stream/promises'
import PDFDocument from 'pdfkit'

export async function exportPdf(orders: AsyncIterable<OrderRow>, filename: string, fontPath: string): Promise<void> {
  const doc = new PDFDocument({ size: 'A4' })
  const out = createWriteStream(filename)
  const done = finished(out)
  // 中途 await 时如果写流先出错，避免变成未处理的 rejection；错误仍由最后的 await done 抛出
  done.catch(() => {})
  doc.pipe(out)
  doc.font(fontPath).fontSize(10)
  for await (const o of orders) {
    // 到页底会自动换页
    doc.text(`${o.id}  ${o.orderNo}  ${o.amount}`)
    if (out.writableNeedDrain) await Promise.race([once(out, 'drain'), done])
  }
  doc.end()
  // 等写完再返回，否则拿到的是不完整的文件
  await done
}
```

---

## 异步任务化

状态机、线程池、恢复见 async-task-pattern，这里只列导出特有的部分：独立临时目录、无论成败都清理、存 key 不存 URL、失败原因不泄露异常信息。

### Java

```java
public class ExportJob {

    private static final Logger log = LoggerFactory.getLogger(ExportJob.class);

    private final ObjectStorage storage;
    private final ExportTaskRepository tasks;

    public ExportJob(ObjectStorage storage, ExportTaskRepository tasks) {
        this.storage = storage;
        this.tasks = tasks;
    }

    // 由导出专用线程池调用
    public void run(String taskId, String objectKey, FileGenerator generator) {
        Path dir = null;
        try {
            dir = Files.createTempDirectory("export-");
            Path file = dir.resolve("data.xlsx");
            generator.generate(file);
            storage.upload(objectKey, file);
            tasks.succeed(taskId, objectKey);
        } catch (BusinessException e) {
            tasks.fail(taskId, e.getMessage());
        } catch (Throwable e) {
            log.error("导出失败 taskId={}", taskId, e);
            tasks.fail(taskId, "导出失败，请稍后重试");
        } finally {
            if (dir != null) {
                FileSystemUtils.deleteRecursively(dir.toFile());
            }
        }
    }
}
```

### Python：Celery

```python
import logging
import tempfile
from pathlib import Path

logger = logging.getLogger(__name__)


@celery_app.task(soft_time_limit=1800)
def export_orders_task(task_id: str, object_key: str, query: dict) -> None:
    # with 退出时删除整个目录，成功、失败、超时都会清理
    with tempfile.TemporaryDirectory(prefix="export-") as tmp:
        path = Path(tmp) / "data.xlsx"
        try:
            export_xlsx(OrderReader(query), str(path))
            storage.upload(object_key, path)
            tasks.succeed(task_id, object_key)
        except BusinessError as e:
            tasks.fail(task_id, str(e))
        except Exception:
            logger.exception("导出失败 task_id=%s", task_id)
            tasks.fail(task_id, "导出失败，请稍后重试")
```

### Go：固定数量的 worker

```go
type ExportJob struct {
	TaskID    string
	ObjectKey string
	Reader    OrderReader
}

func StartExportWorkers(ctx context.Context, n int, jobs <-chan ExportJob, d Deps) *sync.WaitGroup {
	var wg sync.WaitGroup
	for i := 0; i < n; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for job := range jobs {
				if err := runExport(ctx, job, d); err != nil {
					slog.Error("导出失败", "taskId", job.TaskID, "err", err)
					d.Tasks.Fail(ctx, job.TaskID, "导出失败，请稍后重试")
				}
			}
		}()
	}
	return &wg
}

// 单独成函数，让 defer 在每个任务结束时执行，而不是 worker 退出时
func runExport(ctx context.Context, job ExportJob, d Deps) (err error) {
	defer func() {
		// 一个任务 panic 不应让整个进程退出
		if p := recover(); p != nil {
			err = fmt.Errorf("panic: %v", p)
		}
	}()
	dir, err := os.MkdirTemp("", "export-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(dir)

	path := filepath.Join(dir, "data.xlsx")
	if err := ExportXLSX(job.Reader, path); err != nil {
		return err
	}
	if err := d.Storage.Upload(ctx, job.ObjectKey, path); err != nil {
		return err
	}
	return d.Tasks.Succeed(ctx, job.TaskID, job.ObjectKey)
}
```
