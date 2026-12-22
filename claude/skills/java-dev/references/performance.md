# 性能

先保证正确，再测量，最后优化。没有数据时不改写可读的代码。

## 排查顺序

1. 数据库：慢 SQL、循环查询、缺索引（见 query-performance-safety）
2. 外部调用：是否串行、有没有超时
3. 连接池、线程池是否排队
4. 最后才看 Java 代码本身

多数慢接口停在前两步就能解决。

## 连接池（HikariCP）

```yaml
spring:
  datasource:
    hikari:
      maximum-pool-size: 10
      # 毫秒：取不到连接时的等待上限
      connection-timeout: 3000
      # 毫秒：要比数据库或中间网络设备的连接时限短几秒以上
      max-lifetime: 1200000
```

- 大小起点：**数据库服务器** CPU 核数 × 2 + 有效磁盘数（HikariCP 官方建议），不是应用服务器的核数。所有实例的连接数加起来不能超过数据库的上限。
- 连接不够用时，先查事务里有没有远程调用、有没有连接泄漏（`leak-detection-threshold`），再考虑调大。
- `connection-timeout` 默认 30 秒，数据库出问题时所有请求都会卡满 30 秒，建议调小。
- `minimum-idle` 默认等于最大值，官方建议保持默认，让池大小固定。

## 集合与 Stream

- 已知大小时指定容量：`new ArrayList<>(size)`。`HashMap` 要考虑负载因子，写 `new HashMap<>((int) (size / 0.75f) + 1)`；Java 19+ 用 `HashMap.newHashMap(size)`。只在数据量大或热点路径上值得做。
- 数值计算用 `mapToInt` / `mapToLong`，避免反复装箱。
- 同一个集合要多个统计结果时，一次循环完成；Java 12+ 可以用 `Collectors.teeing`。
- `parallelStream` 只用于大数据量的纯计算。它与全局共享线程，里面不能有数据库或网络调用。
- 大结果集不要一次读进内存，按 id 分批或流式读取；导出见 streaming-export-safety。
- 缩小 `synchronized` 的范围，锁里不做 I/O。

## 分析工具

```bash
# 线程卡在哪里：间隔几秒抓 3 次，对比同一线程的堆栈
jstack <pid>

# 哪类对象最多。:live 会触发一次 Full GC，线上慎用
jmap -histo:live <pid> | head -30

# CPU 火焰图（async-profiler）
./profiler.sh -d 30 -f profile.html <pid>
```

| 用途 | Java 8 | Java 9+ |
|---|---|---|
| GC 日志 | `-XX:+PrintGCDetails -XX:+PrintGCDateStamps -Xloggc:gc.log` | `-Xlog:gc*:file=gc.log:time,uptime` |
| 内存溢出时转储 | `-XX:+HeapDumpOnOutOfMemoryError -XX:HeapDumpPath=/data/dump` | 相同 |

- `PrintGCDateStamps` 等参数在 Java 9+ 已移除，照搬会导致 JVM 无法启动。
- 容器里用 `-XX:MaxRAMPercentage=70`（8u191+，数值是经验值）代替写死的 `-Xmx`，给堆外内存留空间。
- 也可以用 JFR、VisualVM、JProfiler。
