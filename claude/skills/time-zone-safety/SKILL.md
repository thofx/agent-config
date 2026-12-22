---
name: time-zone-safety
description: 日期计算与时区约定，防止统计错位、差 8 小时、到期日算错。当代码取当前时间（now()、new Date()、time.Now()）、加减月份或算账期到期日、算周/月/日起点、处理数据库时间字段或时间序列化、写定时任务时触发。
---

# 日期计算与时区安全

项目自身规范优先于本技能。动手前先看项目已有的业务时区常量、时间字段类型（`DATETIME` / `timestamptz` / 毫秒 `BIGINT`）和日期库，沿用同一套，不要混入第二种。

**何时读 references**
- `references/date-calc.md`：写月份加减、账期、周期起点、固定日循环的代码时（Java / Go / TS / Python）。
- `references/storage-and-transport.md`：涉及数据库字段类型、JDBC 连接参数、JSON 序列化、前后端传输、Docker、定时任务时。

---

## 约定：「N 个月后」保持日不变

「N 个月后」「账期 N 个月」「有效期 N 个月」默认是**日期加 N 个月，日不变**。模型容易自作主张对齐到月末，这是错的。

| 输入 | 正确 | 错误 |
|---|---|---|
| 2025-09-27 + 3 个月 | 2025-12-27 | 2025-12-31 |
| 2025-10-24 + 3 个月 | 2026-01-24 | 2026-01-31 |
| 2026-03-15 - 1 个月 | 2026-02-15 | 2026-02-28 |

- **只有需求明确写了「月末」「月底」「自然月」「到月底」「endOfMonth」时才对齐月末。**
- 目标月没有这一天时，取该月最后一天：2025-01-31 + 1 个月 = 2025-02-28。这是截断，不是对齐月末：2025-09-30 + 1 个月 = 2025-10-30，不是 10-31。
- 「N 天」就是加 N 天，不要换算成月；「1 个月」也不等于 30 天。
- 到期日当天还能不能用、起始日算不算第一天，需求没写就问清楚，或沿用项目已有口径，并写进注释。

### 用语言原生 API，不要手算每月天数

| 语言 | 加 N 个月 | 1 月 31 日 + 1 个月 |
|---|---|---|
| Java | `LocalDate.plusMonths(n)` | 2-28，自动截断 |
| **Go** | **`AddDate(0, n, 0)` 会溢出，必须修正** | **3-03**，不是 2-28 |
| dayjs / date-fns | `.add(n, 'month')` / `addMonths` | 2-28，自动截断 |
| 原生 JS | 不要用 `setMonth` | 3-03，溢出 |
| Python | 标准库没有，用 `dateutil` 的 `relativedelta(months=n)` | 2-28，自动截断 |
| PostgreSQL / MySQL | `+ INTERVAL '1 month'` / `DATE_ADD` | 2-28，自动截断 |

```go
// AddMonths 日期加 months 个月；目标月没有这一天时取该月最后一天
func AddMonths(t time.Time, months int) time.Time {
	r := t.AddDate(0, months, 0)
	// 日变小说明溢出到了下个月，退回目标月最后一天
	if r.Day() < t.Day() {
		return r.AddDate(0, 0, -r.Day())
	}
	return r
}
```

**分期要从起始日算，不能逐期累加**：1-31 连续两次加 1 个月得到 3-28，直接加 2 个月是 3-31。写 `start.plusMonths(i)`，不要写 `prev.plusMonths(1)`。

---

## 陷阱 1：裸调 now() 依赖机器时区

开发机是东八区，容器默认 UTC，同一段代码算出的「今天」在每天 0 点到 8 点之间差一天，本地无法复现。

- 项目定义一个业务时区常量，所有「日历视角」的计算都显式传入：`LocalDate.now(BIZ_ZONE)`。面向多时区用户时，时区来自租户或用户设置，不是常量。
- 需要测试的类注入 `Clock`：`LocalDate.now(clock)`。Go 注入 `now func() time.Time`。
- 只表示时刻的可以裸用：`Instant.now()`、`System.currentTimeMillis()`、`Date.now()`、Go 的 `time.Now()`。**一旦要取年月日、星期、小时，就必须指定时区。**
- `ZoneId.systemDefault()`、`time.Local` 和裸调一样依赖机器。
- 测量耗时用单调时钟：`System.nanoTime()`、`time.Since()`、`performance.now()`。
- 同一次业务处理只取一次当前时间往下传，避免跨零点时前后两次不是同一天。

### 嗅探信号

```bash
# Java：依赖默认时区的写法
grep -rnE '(LocalDate|LocalDateTime|LocalTime|YearMonth|ZonedDateTime)\.now\(\)|ZoneId\.systemDefault\(\)|new Date\(\)|Calendar\.getInstance\(\)|new SimpleDateFormat' --include=*.java src/main
# 把周年写成了日历年
grep -rnE '"YYYY[-/年]?' --include=*.java src/main
# Go：时区与月份
grep -rnE 'time\.Local\b|Truncate\(24|AddDate\(0, *[^ ,0]|time\.Parse\(' --include=*.go .
# 前端：用 UTC 字符串截日期、原生月份加减
grep -rnE 'toISOString\(\)\.(slice|substr|split)|setMonth\(' --include=*.ts --include=*.vue --include=*.tsx --include=*.js src
```

---

## 陷阱 2：周、月、日起点算错

```java
LocalDate today = LocalDate.now(BIZ_ZONE);
LocalDate weekStart = today.with(TemporalAdjusters.previousOrSame(DayOfWeek.MONDAY));
LocalDate monthStart = today.withDayOfMonth(1);
Instant startInclusive = monthStart.atStartOfDay(BIZ_ZONE).toInstant();
Instant endExclusive = monthStart.plusMonths(1).atStartOfDay(BIZ_ZONE).toInstant();
```

- **周从哪天开始要明确**，国内业务通常是周一。`WeekFields.of(Locale)` 的结果随 JDK 变化：同是 `Locale.CHINA`，Java 8 是周日，Java 9+ 是周一。dayjs 的 `startOf('week')` 默认是周日，要用 `isoWeek` 插件。
- **Go 的 `Weekday()` 周日是 0**。`now.Weekday() - time.Monday` 在周日得到 -1，会算到下周。用 `(int(weekday) + 6) % 7`。
- **Go 的 `Truncate(24 * time.Hour)` 按 UTC 截断**，东八区得到的是早上 8 点。用 `time.Date(y, m, d, 0, 0, 0, 0, loc)`。
- 毫秒时间戳按天分桶同理：`t - t % 86400000` 是 UTC 的零点，要先加上时区偏移再取模。
- `withDayOfMonth(31)` 在小月抛异常。「每月 31 日」要取 `min(31, 当月天数)`。
- 格式串写 `yyyy`。`YYYY` 是周年：2025-12-29 会显示成 2026-12-29，只在年底出错。

---

## 陷阱 3：区间没用左闭右开

写 `>= start AND < end`，`end` 是下一个周期的起点。

- `BETWEEN` 或 `<= '23:59:59'` 会漏掉最后一秒内的毫秒数据。
- 用 `23:59:59.999` 也不行：MySQL 的 `DATETIME`（无小数位）会四舍五入到**第二天零点**，数据跑到下一天。
- 前端日期范围选 1 日到 31 日，后端把结束日加 1 天再用 `<`。约定好加一天在哪一侧做，只做一次。
- 相邻周期首尾相接、不重叠，汇总时才不会重复统计。

---

## 陷阱 4：数据库与应用时区不一致

先选定一种策略，全项目统一，写进文档：

| 策略 | MySQL | PostgreSQL | Java 类型 | 适用 |
|---|---|---|---|---|
| A. 业务时区存本地时间 | `DATETIME` | `timestamp` | `LocalDateTime` | 单一时区业务，已有项目常见 |
| B. 存绝对时刻 | `TIMESTAMP` | `timestamptz` | `Instant` / `OffsetDateTime` | 跨时区业务，新项目优先 |
| C. 毫秒时间戳 | `BIGINT` | `BIGINT` | `Long` | 要兼容多种数据库 |

生日、账单日这类**纯日期**用 `DATE` + `LocalDate`，不要转成时刻，否则换时区会变成前一天。

最难排查的是混用：
- 同一列有的代码用 `LocalDateTime` 写，有的用 `Timestamp` 写。实测 MySQL 连接 `serverTimezone=UTC`、JVM 在东八区时，两者存进去差 8 小时。
- SQL 里用 `NOW()` / `CURRENT_TIMESTAMP`，应用里用自己算的时间。前者取数据库会话时区，两边可能不同。
- 查询参数类型要与列一致：列存本地时间就传 `LocalDateTime`，存时刻就传 `Instant` 或带偏移的时间。

连接参数和各类型细节见 `references/storage-and-transport.md`。

---

## 陷阱 5：解析和传输时丢掉时区

- 接口传时刻用带偏移的 ISO 8601（`2026-05-14T10:00:00+08:00`）或毫秒时间戳；纯日期传 `yyyy-MM-dd`。接口文档写明不带偏移的字符串按哪个时区理解。
- 收到不带时区的字符串，立即转成时刻：`LocalDateTime.parse(s).atZone(BIZ_ZONE).toInstant()`。
- 比较和排序统一用 `Instant` 或时间戳，不要拿两个来源不同的 `LocalDateTime` 直接比。
- Jackson 把 `"2024-12-31T16:00:00Z"` 反序列化成 `LocalDateTime` 时**直接丢掉 Z，不报错**，结果差 8 小时。前端传 `toISOString()` 时，后端要用 `Instant` 或 `OffsetDateTime` 接收。
- 前端 `new Date('2025-01-02')` 按 UTC 解析，`new Date('2025-01-02T00:00:00')` 按本地时区解析。取本地日期用 `dayjs(d).format('YYYY-MM-DD')`，不要用 `toISOString().slice(0, 10)`，东八区早上 8 点前会少一天。

---

## 陷阱 6：部署环境与夏令时

- 镜像设 `ENV TZ=Asia/Shanghai`，**同时确认装了 `tzdata`**。精简镜像里没有时，`TZ` 不报错，直接当 UTC 用。这只是兜底，代码仍要显式传时区。
- 定时任务的 cron 要指定时区：`@Scheduled(cron = "...", zone = "Asia/Shanghai")`。不指定时，UTC 容器里的「凌晨 1 点」是北京时间上午 9 点。
- 有夏令时的地区，一天可能是 23 或 25 小时。加一天用 `plusDays(1)`，不用加 24 小时；算「今天多长」用两个零点相减。
- 时区用 `Asia/Shanghai`、`America/New_York` 这类地区名，不用 `GMT+8`、`EST`。固定偏移不会处理夏令时；中国 1986~1991 年也实行过夏令时，会影响那几年的生日换算。

---

## 检查清单

- [ ] 「N 个月」保持日不变，没有擅自对齐月末；1 月 31 日、闰年 2 月 29 日、跨年有测试
- [ ] Go 没有直接用 `AddDate` 加月份；分期从起始日推算
- [ ] 取年月日、星期、小时的地方都显式指定时区；统一用项目常量
- [ ] 周起点明确，周日当天有测试
- [ ] 时间区间左闭右开，结束日加一天只做一次
- [ ] 同一列只用一种 Java 类型读写；数据库会话时区与应用一致
- [ ] 接口时间带偏移或用时间戳，文档写明语义
- [ ] 镜像有 tzdata，定时任务指定了时区
- [ ] 测试用固定时钟，并覆盖业务时区 0 点到 8 点之间（此时 UTC 还是前一天）
