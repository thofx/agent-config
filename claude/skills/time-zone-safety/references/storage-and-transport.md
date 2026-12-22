# 时间的存储、传输与部署

## 一、数据库字段

| 类型 | 实际行为 |
|---|---|
| PostgreSQL `timestamptz` | 存绝对时刻，不保存原时区；读出时按会话时区显示 |
| PostgreSQL `timestamp` | 只存字面值。写入 `'2025-01-01 00:00:00+09'` 时**偏移被静默丢弃** |
| MySQL `TIMESTAMP` | 按会话时区转成 UTC 存储，读出再转回；范围只到 2038-01-19，会员「永久有效」存 2099 年会报错 |
| MySQL `DATETIME` | 只存字面值，不转换。默认精度到秒，写入带毫秒的值会**四舍五入**；需要毫秒用 `DATETIME(3)` |
| `DATE` | 纯日期，用于生日、账单日 |
| `BIGINT` 毫秒 | 没有时区歧义，跨库兼容；代价是手工查询不直观，按天分组要自己处理时区 |

按业务日分组：

```sql
-- PostgreSQL，timestamptz 列
SELECT date_trunc('day', created_at AT TIME ZONE 'Asia/Shanghai') AS biz_day, COUNT(*)
FROM orders GROUP BY 1;

-- BIGINT 毫秒列，东八区偏移 28800000；结果是业务日零点的时间戳
SELECT create_time - MOD(create_time + 28800000, 86400000) AS day_start, COUNT(*)
FROM orders GROUP BY create_time - MOD(create_time + 28800000, 86400000);
```

固定偏移的写法只适合没有夏令时的时区。WHERE 条件在应用层算好起止时刻传入，不要对列套函数，否则用不上索引。

按月分区的表，分区边界要和业务查询使用同一个时区，否则月初 8 小时的数据会落进上个月的分区。

## 二、JDBC 连接

### MySQL Connector/J 8

```
jdbc:mysql://host:3306/db?connectionTimeZone=Asia/Shanghai&forceConnectionTimeZoneToSession=true
```

- 8.0.23+ 中 `serverTimezone` 是 `connectionTimeZone` 的别名，**它只告诉驱动怎么换算，不会改数据库会话时区**。实测只设 `serverTimezone=Asia/Shanghai`、服务器为 UTC 时，SQL 里的 `NOW()` 仍是 UTC，比应用时间少 8 小时。
- 加上 `forceConnectionTimeZoneToSession=true`，会话时区才会一起改，`NOW()` 与应用一致。它同时会改变 `TIMESTAMP` 列的读写换算：**已有数据的项目不要直接加**，先核对存量数据是按哪个时区写入的。
- 不控制会话时区时，SQL 里不要用 `NOW()`，时间都由应用传入。
- `useLegacyDatetimeCode` 是 5.1 的参数，8.x 已经没有作用，看到可以删掉。
- `LocalDateTime` 按字面值写入，不做换算；`java.sql.Timestamp` / `java.util.Date` 会从 JVM 时区换算到连接时区。两者混用是「差 8 小时」最常见的原因。

### PostgreSQL

- pgjdbc 用 **JVM 默认时区**设置会话时区。JVM 时区不对，`now()::date`、`date_trunc` 的结果跟着错。
- `timestamptz` 对应 `OffsetDateTime`，`timestamp` 对应 `LocalDateTime`。驱动不直接支持 `Instant` 参数，由 MyBatis 的 TypeHandler 或 Hibernate 转换。
- Hibernate 可用 `hibernate.jdbc.time_zone=UTC` 固定写入时区。已有数据的项目同样不能直接加。

### Go

- go-sql-driver/mysql 默认 `loc=UTC` 且 `parseTime=false`。DSN 加 `parseTime=true&loc=Asia%2FShanghai`，值要做 URL 编码；`loc` 同样不改会话时区，需要时再加 `time_zone=%27%2B08%3A00%27`。
- SQLite 没有时间类型，驱动按字符串存。统一存 UTC 的 RFC 3339 字符串或整数时间戳，否则排序和比较会出错。

## 三、JSON 序列化

### Jackson / Spring Boot

- `java.util.Date` 默认按 UTC 输出。`@JsonFormat(pattern = "yyyy-MM-dd HH:mm:ss")` 不写 `timezone` 时同样是 UTC，少 8 小时。全局配置 `spring.jackson.time-zone: Asia/Shanghai`。
- 这个配置对 `LocalDateTime` **不起作用**，它没有时区，原样输出。
- `LocalDateTime` 接收 `2024-12-31T16:00:00Z` 时丢掉 `Z`，得到 16:00，不报错。
- `OffsetDateTime` 反序列化后默认会换算到 `ObjectMapper` 的时区，时刻不变，偏移会变。

### 前后端

- 响应时间带偏移（`2026-05-14T10:00:00+08:00`）或用毫秒数。秒和毫秒不要混用：10 位是秒，13 位是毫秒。
- Element Plus 日期组件不设 `value-format` 时，v-model 拿到的是 `Date`，经 `JSON.stringify` 变成 UTC 字符串，只选日期时会变成前一天。纯日期设 `value-format="YYYY-MM-DD"`。
- 展示给用户时，要确定是按浏览器时区还是业务时区。对账、报表类应当按业务时区，否则出差的人看到的数字对不上。
- 导出的文件、日志里的时间写明时区。

## 四、Docker 与运行环境

```dockerfile
# Debian / Ubuntu
RUN apt-get update && apt-get install -y --no-install-recommends tzdata && rm -rf /var/lib/apt/lists/*
ENV TZ=Asia/Shanghai

# Alpine
RUN apk add --no-cache tzdata
ENV TZ=Asia/Shanghai
```

缺少 tzdata 时的实测表现：

| 运行环境 | 表现 |
|---|---|
| Shell、C 程序 | `TZ=Asia/Shanghai` 被忽略，按 UTC 运行，不报错 |
| Go | `time.Local` 变成 UTC；`time.LoadLocation` 返回错误 |
| Java | JDK 自带时区数据，能识别 `TZ`，不受影响 |

- Go 用 `scratch`、`distroless/static` 镜像时，在 `main` 包写 `import _ "time/tzdata"`，或编译加 `-tags timetzdata`，把时区数据打进二进制（约 450KB）。
- Java 可用 `-Duser.timezone=Asia/Shanghai` 显式指定。
- Kubernetes 里在 Deployment 设置 `TZ`；CronJob 用 `spec.timeZone`（1.27 起稳定），不设时按控制面的时区。
- CI 的时区通常是 UTC，与开发机不同。测试只在一边失败时，先怀疑时区。

## 五、定时任务

- Spring：`@Scheduled(cron = "0 0 1 * * ?", zone = "Asia/Shanghai")`；编程式用 `new CronTrigger(cron, ZoneId.of("Asia/Shanghai"))`。
- 分布式调度平台按**调度中心**的时区解释 cron，不是执行器的，两边都要设。
- 有夏令时的地区避开凌晨 1 点到 3 点：可能不执行，也可能执行两次。
- 任务统计「昨天」时，业务日期作为参数传入或由触发时间推算，不要在执行时取 `now()`。延迟到第二天、或补跑历史数据时才不会错。
