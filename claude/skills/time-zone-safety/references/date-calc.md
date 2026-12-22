# 日期计算：多语言示例

口径见 SKILL.md：「N 个月」保持日不变，目标月没有这一天时取月末；只有需求明确说月末才对齐。

## 一、Java（8+，java.time）

```java
public final class BizTime {

    /** 业务时区。面向多时区用户时改为从租户或用户设置读取 */
    public static final ZoneId BIZ_ZONE = ZoneId.of("Asia/Shanghai");

    private BizTime() {
    }

    /** 账期 N 个月：日不变 */
    public static LocalDate dueByMonths(LocalDate start, int months) {
        return start.plusMonths(months);
    }

    /** 账期 N 天 */
    public static LocalDate dueByDays(LocalDate start, int days) {
        return start.plusDays(days);
    }

    /** 仅当需求明确写「月末」时使用 */
    public static LocalDate dueAtMonthEnd(LocalDate start, int months) {
        return YearMonth.from(start).plusMonths(months).atEndOfMonth();
    }

    /** 分期还款日：每期都从起始日推算，避免 1 月 31 日之后一直停在 28 日 */
    public static List<LocalDate> installments(LocalDate start, int count) {
        List<LocalDate> dates = new ArrayList<>(count);
        for (int i = 1; i <= count; i++) {
            dates.add(start.plusMonths(i));
        }
        return dates;
    }

    /** 每月固定日：小月取最后一天 */
    public static LocalDate fixedDayOf(YearMonth month, int day) {
        return month.atDay(Math.min(day, month.lengthOfMonth()));
    }

    public static LocalDate weekStart(LocalDate date) {
        return date.with(TemporalAdjusters.previousOrSame(DayOfWeek.MONDAY));
    }

    public static Instant startOfDay(LocalDate date) {
        return date.atStartOfDay(BIZ_ZONE).toInstant();
    }
}
```

「每月 31 日执行，过了就顺延到下月」要重新用 `fixedDayOf(下个月, 31)` 计算，不能对结果 `plusMonths(1)`，否则经过 2 月后就停在 28 日。

不要用 `Calendar`、`Date.setMonth`，也不要写 `switch (month)` 判断天数。`SimpleDateFormat` 非线程安全，用 `DateTimeFormatter`。

### 固定时间测试

```java
public class TodayStats {
    private final Clock clock;

    public TodayStats(Clock clock) {
        this.clock = clock;
    }

    public LocalDate today() {
        return LocalDate.now(clock);
    }
}

// 生产：@Bean Clock clock() { return Clock.system(BizTime.BIZ_ZONE); }

// 测试：北京时间 4 月 1 日 00:30，此时 UTC 还是 3 月 31 日
Clock fixed = Clock.fixed(Instant.parse("2025-03-31T16:30:00Z"), BizTime.BIZ_ZONE);
assertEquals(LocalDate.of(2025, 4, 1), new TodayStats(fixed).today());
```

另外用 `-Duser.timezone=UTC` 把整套测试再跑一遍，能找出漏掉的默认时区依赖。

## 二、Go

```go
var bizZone = mustLoad("Asia/Shanghai")

func mustLoad(name string) *time.Location {
	loc, err := time.LoadLocation(name)
	if err != nil {
		// 镜像缺少 tzdata 时会走到这里，启动即失败好过悄悄用 UTC
		panic(fmt.Errorf("加载时区 %s: %w", name, err))
	}
	return loc
}

// AddMonths 日期加 months 个月；目标月没有这一天时取该月最后一天
func AddMonths(t time.Time, months int) time.Time {
	r := t.AddDate(0, months, 0)
	if r.Day() < t.Day() {
		return r.AddDate(0, 0, -r.Day())
	}
	return r
}

// EndOfMonth 仅当需求明确写「月末」时使用
func EndOfMonth(t time.Time) time.Time {
	y, m, _ := t.Date()
	// 下个月的第 0 天就是本月最后一天
	return time.Date(y, m+1, 0, 0, 0, 0, 0, t.Location())
}

func StartOfDay(t time.Time, loc *time.Location) time.Time {
	y, m, d := t.In(loc).Date()
	return time.Date(y, m, d, 0, 0, 0, 0, loc)
}

// StartOfWeek 返回周一零点
func StartOfWeek(t time.Time, loc *time.Location) time.Time {
	local := t.In(loc)
	y, m, d := local.Date()
	// Weekday 周日为 0，换算成距周一的天数
	offset := (int(local.Weekday()) + 6) % 7
	return time.Date(y, m, d-offset, 0, 0, 0, 0, loc)
}
```

- 加 N 天用 `AddDate(0, 0, n)`，它没有溢出问题。
- 先 `t.In(loc)` 再加减月份。UTC 时间的「日」和业务时区可能不是同一天。
- 解析不带时区的字符串用 `time.ParseInLocation(layout, s, loc)`，`time.Parse` 默认当 UTC。
- 比较时刻用 `Equal`，`==` 还会比较时区指针。
- `time.FixedZone("CST", 8*3600)` 不依赖 tzdata，只适合没有夏令时、不处理历史日期的场景。

测试时注入时间来源：

```go
type Service struct {
	now func() time.Time
}

// 生产传 time.Now，测试传固定值
svc := &Service{now: func() time.Time {
	return time.Date(2025, 3, 31, 16, 30, 0, 0, time.UTC)
}}
```

## 三、TypeScript

```typescript
import dayjs from 'dayjs';
import isoWeek from 'dayjs/plugin/isoWeek';
import utc from 'dayjs/plugin/utc';
import timezone from 'dayjs/plugin/timezone';

dayjs.extend(isoWeek);
dayjs.extend(utc);
dayjs.extend(timezone);

const BIZ_ZONE = 'Asia/Shanghai';

export function dueByMonths(start: string, months: number): string {
  return dayjs(start).add(months, 'month').format('YYYY-MM-DD');
}

export function dueByDays(start: string, days: number): string {
  return dayjs(start).add(days, 'day').format('YYYY-MM-DD');
}

// 业务时区的今天和本周一，不受浏览器或服务器时区影响
export const bizToday = () => dayjs().tz(BIZ_ZONE).format('YYYY-MM-DD');
export const bizWeekStart = () => dayjs().tz(BIZ_ZONE).startOf('isoWeek').format('YYYY-MM-DD');
```

- `endOf('month')` 只在需求明确写月末时使用。
- date-fns 用 `addMonths(date, n)`、`subMonths`，同样自动截断。入参要用 `parseISO('2025-09-27')`；`new Date('2025-09-27')` 是 UTC 零点，在西半球时区会变成前一天。
- luxon：`DateTime.now().setZone(BIZ_ZONE).startOf('week')`，默认周一。
- 不要用原生 `setMonth()`，会溢出。
- 测试固定时间：Vitest 用 `vi.useFakeTimers()` + `vi.setSystemTime(...)`，并用 `TZ=UTC` 环境变量再跑一遍。

## 四、Python（3.9+）

```python
from datetime import date, datetime, timedelta
from zoneinfo import ZoneInfo

from dateutil.relativedelta import relativedelta

BIZ_ZONE = ZoneInfo("Asia/Shanghai")

def due_by_months(start: date, months: int) -> date:
    return start + relativedelta(months=months)

def biz_now() -> datetime:
    return datetime.now(tz=BIZ_ZONE)

def week_start(now: datetime) -> datetime:
    monday = now - timedelta(days=now.weekday())
    return monday.replace(hour=0, minute=0, second=0, microsecond=0)
```

- `datetime.now()`、`datetime.utcnow()` 返回不带时区的值；`utcnow()` 从 3.12 起弃用，用 `datetime.now(timezone.utc)`。
- 带时区和不带时区的 `datetime` 比较大小会抛 `TypeError`。
- 不要写 `timedelta(days=30 * n)` 代替月份。
- Windows 和部分精简镜像没有系统时区库，要安装 `tzdata` 包。

## 五、必测用例

| 输入 | 期望 | 防什么 |
|---|---|---|
| 2025-09-27 + 3 月 | 2025-12-27 | 擅自对齐月末 |
| 2025-09-30 + 1 月 | 2025-10-30 | 把截断写成了对齐月末 |
| 2025-01-31 + 1 月 | 2025-02-28 | Go、JS 溢出到 3 月 |
| 2024-01-31 + 1 月 | 2024-02-29 | 闰年 |
| 2025-10-31 + 4 月 | 2026-02-28 | 跨年加截断 |
| 2025-01-31 - 2 月 | 2024-11-30 | 负数月份 |
| 2025-01-31 分 3 期 | 2-28、3-31、4-30 | 逐期累加 |
| 周日 2025-03-30 的周起点 | 2025-03-24 | Go 的 Weekday、周日起始 |
| UTC 2025-03-31 16:30 的业务日 | 2025-04-01 | 依赖机器时区 |
