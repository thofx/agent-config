# Java 与 Spring Boot 版本差异

以项目声明的目标版本为准。本机 JDK 往往更高，IDE 不报错不代表目标环境能运行。

## 新语法和 API 从哪个版本开始

| 起始版本 | 语法 | 常用 API |
|---|---|---|
| 9 | 接口私有方法、`try (已有变量)`、匿名类用 `<>` | `List.of` / `Set.of` / `Map.of`、`Optional.or` / `ifPresentOrElse` / `stream`、`takeWhile` / `dropWhile`、`Objects.requireNonNullElse`、`CompletableFuture.orTimeout` / `completeOnTimeout` / `failedFuture`、`InputStream.readAllBytes` / `transferTo`、`Duration.toSeconds`、`LocalDate.ofInstant` / `datesUntil` |
| 10 | `var` | `List.copyOf`、`Collectors.toUnmodifiableList`、无参 `Optional.orElseThrow()`、`URLEncoder.encode(String, Charset)` |
| 11 | lambda 参数用 `var` | `String.isBlank` / `strip` / `repeat` / `lines`、`Files.readString`、`Path.of`、`Optional.isEmpty`、`Predicate.not`、`java.net.http.HttpClient`、`Collection.toArray(IntFunction)` |
| 12 | | `Collectors.teeing` |
| 14 | `switch` 表达式 | |
| 15 | 文本块 `"""` | |
| 16 | `record`、`instanceof` 模式匹配 | `Stream.toList()` |
| 17 | `sealed` | |
| 21 | `switch` 模式匹配、record 解构 | 虚拟线程、`List.getFirst` / `reversed` |

## Java 8 的替代写法

| 不能用 | 改用 |
|---|---|
| `List.of(a, b)` | `Collections.unmodifiableList(Arrays.asList(a, b))`，或 Guava `ImmutableList.of` |
| `Map.of(...)` | 静态块填充后 `Collections.unmodifiableMap`，或 Guava `ImmutableMap.of` |
| `stream.toList()` | `collect(Collectors.toList())` |
| `optional.orElseThrow()` | `orElseThrow(() -> new IllegalStateException("..."))` |
| `optional.isEmpty()` | `!optional.isPresent()` |
| `s.isBlank()` | commons-lang3 `StringUtils.isBlank(s)`，同时处理 `null` |
| `s.repeat(n)` | `StringUtils.repeat(s, n)` |
| `Files.readString(p)` | `new String(Files.readAllBytes(p), StandardCharsets.UTF_8)` |
| `in.readAllBytes()` | commons-io `IOUtils.toByteArray(in)`，或循环读取 |
| `duration.toSeconds()` | `duration.getSeconds()` |
| `LocalDate.ofInstant(i, zone)` | `i.atZone(zone).toLocalDate()` |
| `future.orTimeout(...)` | 见 `concurrency.md` |
| 文本块 | 字符串拼接，长 SQL 放进 Mapper XML |
| `record` | Lombok `@Value`，或 `@Data` |

## 容易误判的差异

- `Collectors.toList()` 返回可变的 `ArrayList`；`Stream.toList()` 返回不可变列表。升级时批量替换，后面有 `add` / `sort` 的地方会抛 `UnsupportedOperationException`。
- `List.of` / `Map.of` 不允许 `null`，连 `List.of(1).contains(null)` 都抛 NPE；`Map.of` 的遍历顺序不固定。
- 默认字符集从 Java 18 起是 UTF-8，之前跟随操作系统（中文 Windows 是 GBK）。读写文件、`getBytes()`、`new String(bytes)` 一律显式写 `StandardCharsets.UTF_8`。
- `ConcurrentHashMap.computeIfAbsent` 的映射函数里再改同一个 map：Java 9+ 抛 `Recursive update`，Java 8 可能死循环。
- Java 11 移除了 JAXB、`javax.annotation` 等模块，用到时要显式加依赖。

## 用高版本 JDK 构建低版本目标

`-source 8 -target 8` 只限制语法，不检查 API。用 `release`：

```xml
<properties>
    <maven.compiler.release>8</maven.compiler.release>
</properties>
```

- `--release` 是 JDK 9 才有的 javac 选项。构建机可能仍用 JDK 8 时，把它放进 `<jdk>[9,)</jdk>` 激活的 profile。
- 手动检查单个文件：`javac --release 8 Foo.java`。
- 用 JDK 21 编译需要 Lombok 1.18.30 以上。JDK 23 起默认不再运行 classpath 上的注解处理器，需要配置 `-proc:full` 或 `annotationProcessorPaths`。

选依赖版本时也要看 Java 下限：Caffeine 3、HikariCP 5、Mockito 5 要求 Java 11；Spring Boot 3、mybatis-spring 3 要求 Java 17。能用 Spring Boot BOM 管理的依赖不要自己写版本号。

## Spring Boot 2.x 与 3.x

| 项目 | 2.x | 3.x |
|---|---|---|
| Java 下限 | 8 | 17 |
| 包名 | `javax.servlet` / `validation` / `persistence` / `annotation` | `jakarta.*` |
| RestTemplate 配 Apache | HttpClient 4 | HttpClient 5 |
| Security | `antMatchers`，2.7 起弃用 `WebSecurityConfigurerAdapter` | `SecurityFilterChain` + `requestMatchers` |
| Redis 配置前缀 | `spring.redis.*` | `spring.data.redis.*` |
| 自动装配注册 | `META-INF/spring.factories`，2.7 起支持新文件 | 只认 `META-INF/spring/org.springframework.boot.autoconfigure.AutoConfiguration.imports` |
| URL 末尾斜杠 | `/users/` 能匹配 `/users` | 默认不匹配，返回 404 |
| MyBatis starter | 2.x | 3.x；MyBatis-Plus 换成 `mybatis-plus-spring-boot3-starter` |
| 接口文档 | springfox 或 springdoc 1.x | springdoc 2.x |
| Hibernate | 5.x | 6.x |

- `javax.sql`、`javax.crypto`、`javax.net` 属于 JDK，不要改成 `jakarta`。
- 循环依赖从 Boot **2.6** 起默认禁止，不是 3.x 才有。
- Spring 6.1（Boot 3.2）起必须用 `-parameters` 编译，否则 `@RequestParam`、`@PathVariable`、`@Param` 省略名字时会报找不到参数名。用 `spring-boot-starter-parent` 时已默认开启，自己写父 POM 时要手动加。

## 虚拟线程（Java 21）

- Boot 3.2+ 用 `spring.threads.virtual.enabled=true` 开启。
- 只适合 I/O 等待多的任务，对 CPU 密集任务没有帮助。
- 不要池化虚拟线程。限制并发用 `Semaphore`：线程不再是瓶颈后，压力会直接打到连接池和下游。
- Java 21~23 中，在 `synchronized` 里做阻塞 I/O 会占住载体线程，这类代码改用 `ReentrantLock`。
