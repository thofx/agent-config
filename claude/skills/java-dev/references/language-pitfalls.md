# 语言与标准库的坑

目录：集合 / 不可变集合 / 字符串 / 数值 / 判等 / 空值 / 日期加减 / 异常 / 日志

## 集合

| 写法 | 结果 | 改用 |
|---|---|---|
| `Arrays.asList(a, b).add(c)` | `UnsupportedOperationException` | `new ArrayList<>(Arrays.asList(a, b))` |
| `Arrays.asList(new int[]{1, 2})` | 得到只有一个元素的 `List<int[]>` | `Arrays.stream(arr).boxed()` |
| `Collectors.toMap(k, v)` 有重复 key | `IllegalStateException`。Java 8 的报错信息里写的是**值**而不是 key | 第三个参数写合并规则，并确认丢掉哪个是对的 |
| `Collectors.toMap` 的 value 为 `null` | NPE，**写了合并函数也一样** | 先过滤，或用循环 `put` |
| `Collectors.groupingBy` 的 key 为 `null` | NPE | 先过滤，或给默认分组 |
| `toMap` 后依赖顺序 | `HashMap` 不保证顺序 | 第四个参数传 `LinkedHashMap::new` |
| `subList` 后修改原列表 | 再访问子列表抛 `ConcurrentModificationException` | `new ArrayList<>(list.subList(a, b))` |
| 把 `subList` 放进消息、缓存、RPC 参数 | 没有实现 `Serializable`，Java 序列化失败；还会引用整个原列表 | 同上 |
| 遍历时 `list.remove(x)` | `ConcurrentModificationException`，或漏处理元素 | `removeIf` |
| `List<Integer>.remove(1)` | 按下标删除 | `remove(Integer.valueOf(1))` |
| 比较器写 `a - b` | 溢出后顺序错误 | `Integer.compare`、`Comparator.comparing` |
| 排序字段有 `null` | NPE | `Comparator.comparing(X::getTime, Comparator.nullsLast(Comparator.naturalOrder()))` |

- 返回集合的方法没有数据时返回空集合，不返回 `null`。返回 `Collections.emptyList()` 时调用方不能 `add`。
- 大列表反复 `list.contains()` 是平方级复杂度，先转成 `HashSet`。

## 不可变集合

`static final` 只保证引用不变，内容仍可被任何地方修改。常量集合要做成不可变的：

| 方式 | 版本 | 特点 |
|---|---|---|
| `List.of` / `Set.of` / `Map.of`、`copyOf` | 9 / 10 | 首选。不允许 `null`；`Set.of` / `Map.of` 遇到重复值直接抛异常，遍历顺序不固定 |
| Guava `ImmutableList` / `ImmutableSet` / `ImmutableMap` | 8 可用 | 不允许 `null`，**保持插入顺序**；`ImmutableSet.of` 自动去重 |
| Guava `ImmutableSortedMap` | 8 可用 | 需要按 key 有序遍历时用 |
| `Collections.unmodifiableXxx` | 8 | 只是视图，原集合变了它也变；允许 `null` |

```java
// 少量固定元素用 of
private static final ImmutableMap<String, String> PERIOD_NAMES = ImmutableMap.of(
        "M", "月度",
        "Q", "季度",
        "Y", "年度");

// 元素多或需要动态构建时用 builder
private static final ImmutableMap<String, Integer> LEVELS = ImmutableMap.<String, Integer>builder()
        .put("LOW", 1)
        .put("MIDDLE", 2)
        .put("HIGH", 3)
        .build();
```

- 从已有集合创建用 `copyOf`，Stream 收集用 `ImmutableSet.toImmutableSet()`。
- 项目没有 Guava 时不要为此引入，Java 8 用静态块加 `Collections.unmodifiableMap`。

## 字符串

`String.split` 的参数是**正则**：

```java
// 错误：. 匹配任意字符，得到空数组
"192.168.1.1".split(".");

// 正确
"192.168.1.1".split("\\.");
"192.168.1.1".split(Pattern.quote("."));
```

| | `String.split(regex)` | commons-lang3 `StringUtils.split(str, chars)` |
|---|---|---|
| 分隔符 | 正则，`.`、`\|`、`*`、`+` 要转义 | **字符集合**：`split("a-b>c", "->")` 按 `-` 和 `>` 分别切。按整串切用 `splitByWholeSeparator` |
| 输入 `null` | NPE | 返回 `null` |
| 连续分隔符 | 产生空串：`"/home//user/".split("/")` 得到 `["", "home", "", "user"]` | 合并，得到 `["home", "user"]` |
| 末尾空串 | 默认丢弃，`split(",", -1)` 保留 | 丢弃 |

- **解析固定列数的数据（CSV、日志）用 `split(sep, -1)`**，否则末尾列为空时列数变少，数组越界。同理不能用 `StringUtils.split`，空列会让后面的列错位。
- 反复使用的正则编译成 `static final Pattern`。
- 循环里拼接用 `StringBuilder`，有分隔符用 `String.join` 或 `Collectors.joining`。
- `toLowerCase()` 处理协议名、编码等标识时加 `Locale.ROOT`，土耳其语环境下 `I` 的小写不是 `i`。
- 判空用 `StringUtils.isBlank`，不手写 `s != null && !s.isEmpty()`。

## 数值

- `new BigDecimal(0.1)` 得到 `0.1000000000000000055...`。用 `new BigDecimal("0.1")` 或 `BigDecimal.valueOf(0.1)`。
- `equals` 比较精度，`1.0` 不等于 `1.00`，放进 `HashSet` 也是两个元素。比大小用 `compareTo`，判断正负用 `signum()`。
- `divide` 除不尽时抛 `ArithmeticException`，写明精度和舍入：`a.divide(b, 2, RoundingMode.HALF_UP)`。
- 中间结果保留更多位数，只在最后舍入。按比例分摊时，最后一份用总额减去前面的和。
- 对象不可变，`a.add(b)` 要接住返回值。
- `stripTrailingZeros()` 后 `toString()` 可能是 `1E+2`，输出用 `toPlainString()`。
- `int` 相乘会溢出且不报错：`24 * 3600 * 1000 * 30` 是负数。首个操作数写成 `24L`，关键计算用 `Math.multiplyExact`。

## 判等

- 包装类型不用 `==`。`Integer` 只缓存 -128~127，测试用小数字能过，线上 id 大了就错。
- `Long` 与 `Integer` 的 `equals` 永远是 `false`，所以 `Map<Long, V>.get(1)`、`List<Long>.contains(1)` 都查不到，而且编译不报错。
- 三元表达式混用基本类型和包装类型会拆箱：`Integer x = flag ? 0 : countOrNull;` 在 `countOrNull` 为 `null` 时抛 NPE。
- Lombok 继承：
  - 子类只写 `@Data`，判等**不看父类字段**，id 不同的两个对象也相等。
  - 子类写 `@EqualsAndHashCode(callSuper = true)`，而父类没有实现 `equals`，会用 `Object` 的引用比较，内容相同也不相等。父类也要加。
- 放进 `HashSet` 或作为 `Map` key 之后，不要再修改参与 `hashCode` 的字段。

## 空值

- 「可能没有」的单个返回值用 `Optional`，或按项目约定返回 `null` 并写在注释里。同一项目保持一致。
- `Optional` 不用作字段、参数、集合元素；不要直接 `get()`。
- `orElse(expensive())` 无论有没有值都会执行，有代价或有副作用时用 `orElseGet`。
- 公共方法开头用 `Objects.requireNonNull(user, "user")` 尽早失败。
- `Boolean` 判断写 `Boolean.TRUE.equals(flag)`。`RedisTemplate.hasKey` 等方法在管道和事务里返回 `null`，直接放进 `if` 会 NPE。

## 日期加减

「N 个月后」就是 `plusMonths(N)`，日期不变。只有需求明确说「月末」时才用 `YearMonth.atEndOfMonth()`：

```java
LocalDate invoiceDate = LocalDate.of(2025, 9, 27);

// 正确：账期 3 个月，2025-12-27
LocalDate due = invoiceDate.plusMonths(3);

// 错误：需求没说月末，却对齐到了 2025-12-31
LocalDate wrong = YearMonth.from(invoiceDate).plusMonths(3).atEndOfMonth();
```

- 目标月没有这一天时取月末：1 月 31 日加 1 个月是 2 月 28 日。
- **不要逐月累加**：1 月 31 日加 1 个月再加 1 个月是 3 月 28 日，直接加 2 个月是 3 月 31 日。分期账单每期都从起始日计算 `start.plusMonths(i)`。
- 账期按天用 `plusDays`，「30 天」和「1 个月」不能互换。
- 不手写每月天数，不用 `Calendar`。

「今天」取自哪个时区、周和月的起点、数据库时间字段见 time-zone-safety。

## 异常

- 捕获具体异常；转换异常时把原异常作为 `cause` 传入，否则丢失堆栈。
- 只在能处理的地方捕获。每层都 catch、记日志、再抛，同一个错误会出现好几份堆栈。
- 顶层（全局异常处理、任务入口、消息监听）才捕获 `Exception`。
- 全局异常处理对外只返回通用提示，不返回 SQL、类名、堆栈。
- `finally` 里不要 `return`，会吞掉异常。
- 流、连接、`Files.lines()` / `Files.list()` 都要放进 `try-with-resources`，后两个很容易漏，会耗尽文件句柄。
- 业务异常继承 `RuntimeException`，带错误码。先找项目里已有的，不要新建一个。

## 日志

- 异常放在最后一个参数，不占占位符：`log.error("支付失败 orderId={}", orderId, e)`。写成 `log.error("失败 {}", e.getMessage())` 会丢掉堆栈，NPE 时只打印 `null`。
- 级别：`error` 需要人处理；`warn` 可预期的异常（重复提交、降级）；`info` 关键业务节点；`debug` 排查细节。用户输错密码不是 `error`。
- 循环里不逐条打 `info`，结束后打一条汇总，写明总数、成功、失败。
- 参数计算有代价时先判断 `log.isDebugEnabled()`。
- 带上能定位的业务 id。不用 `System.out` 和 `printStackTrace()`。
