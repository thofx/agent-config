# JS / TS 日期处理

「当前时间、周月起点、跨时区比较」等规则见 time-zone-safety。这里只写前端库的用法和坑。

## N 个月后

「N 个月」用库的加减，保持日不变。只有需求明确写「月末」才用 `endOf('month')`。

```ts
import dayjs from 'dayjs'

// 2025-12-27
const due = dayjs('2025-09-27').add(3, 'month').format('YYYY-MM-DD')

// 错误：擅自对齐月末，得到 2025-12-31
const wrong = dayjs('2025-09-27').add(3, 'month').endOf('month')
```

```ts
import { addMonths, format, parseISO } from 'date-fns'

// 2025-12-27。date-fns 的格式串是小写 yyyy-MM-dd，与 dayjs 不同
const due = format(addMonths(parseISO('2025-09-27'), 3), 'yyyy-MM-dd')
```

- 目标月没有这一天时，两个库都取当月最后一天：1 月 31 日加 1 个月是 2 月 28 日。
- 分期账单每期都从**起始日**计算。逐期累加会漂移：1 月 31 日先加 1 个月再加 1 个月是 3 月 28 日，直接加 2 个月是 3 月 31 日。
- 不手写 `setMonth()` 或月份天数。原生 `setMonth` 会溢出，1 月 31 日设成 2 月得到 3 月 3 日。
- 账期以后端计算结果为准，前端只做展示或预览，避免两边口径不同。

## 账期与到期日

```ts
import dayjs from 'dayjs'

export const dueDateByMonths = (start: string, months: number) =>
  dayjs(start).add(months, 'month').format('YYYY-MM-DD')

export const dueDateByDays = (start: string, days: number) =>
  dayjs(start).add(days, 'day').format('YYYY-MM-DD')
```

判断逾期按「天」比较，`dayjs().isAfter(due, 'day')`，到期当天不算逾期。直接比较时间戳会让到期日当天就显示逾期。

## 解析与序列化

- `new Date('2026-01-01')` 按 UTC 解析，`new Date('2026-01-01 00:00:00')` 按本地时区解析，两者相差一个时区偏移。纯日期字符串用 dayjs 或 `parseISO`，它们按本地时区处理。
- 后端把 Long 时间戳序列化成字符串时，`new Date('1779340069907')` 是 `Invalid Date`；`dayjs('1779340069907')` 更危险，会解析成一个**看似合法的错误日期**。先 `Number(value)`。
- `dayjs(undefined)` 是当前时间，`dayjs(null)` 是无效日期。字段缺失时会静默显示成今天，格式化前先判空。
- 取本地日期不要用 `toISOString().slice(0, 10)`，东八区早上 8 点前会得到前一天。用 `dayjs().format('YYYY-MM-DD')`。
- `JSON.stringify` 会把 `Date` 转成 UTC 字符串，请求体里先格式化成接口约定的格式。
- 与后端约定单位：秒还是毫秒。`dayjs.unix()` 接收秒。

## dayjs 使用

- 对象不可变，`d.add(1, 'day')` 不改变 `d`，要接住返回值。
- 时区、相对时间、自定义格式解析、`isSameOrBefore` 等是插件，要先 `dayjs.extend(...)`。
- 周的起始日随 locale 变化，默认是周日。统计用 `isoWeek` 插件固定周一。
- Element Plus 和 antd 5+ 的日期控件已依赖 dayjs，用它们的项目直接用 dayjs，不再引入其他日期库。
