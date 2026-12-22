---
name: java-dev
description: Java / Spring Boot 开发与踩坑规范：事务与代理失效、Bean 冲突、循环依赖、参数校验、MyBatis / JPA、并发与线程池、HTTP 客户端、测试。编写、修改、审查 Java 代码或 Mapper XML，排查 Spring 启动与运行问题时使用。
paths:
  - "**/*.java"
  - "**/pom.xml"
  - "**/build.gradle"
  - "**/build.gradle.kts"
  - "**/*Mapper.xml"
  - "**/mapper/**/*.xml"
---

# Java 开发规范

项目自身规范优先于本技能。适用 Java 8~21、Spring Boot 2.x / 3.x、MyBatis 与 JPA，带版本条件的内容只在对应版本成立。

## 动手前先确认

1. **Java 版本**：看 `pom.xml` / `build.gradle` 的 `java.version`、`release`、`source`，不要看本机 `java -version`。
2. **Spring Boot 版本**：2.x 用 `javax.*`，3.x 用 `jakarta.*`（最低 Java 17）。
3. **持久层**：MyBatis、MyBatis-Plus、tk.mybatis 还是 JPA，它们对 `null` 条件和逻辑删除的处理不同。
4. **数据库**：PostgreSQL 与 MySQL 在「唯一冲突后能否继续」「快照可见性」上行为相反。
5. **已有写法**：先找同类代码，沿用它的分层、返回类型、异常类、对象转换工具。

## 何时读 references

| 场景 | 文件 |
|---|---|
| 不确定某个 API / 语法能否用、Boot 2 升 3 | `references/java-versions.md` |
| 事务、代理、事件、`@Async`、循环依赖、启动报 Bean 错误、Auth Filter | `references/spring.md` |
| 参数校验、JSON 字段丢失、更新接口、分页参数 | `references/web-api.md` |
| 写 Mapper / XML、批量写入、逻辑删除、多数据库兼容 | `references/mybatis.md` |
| JPA Repository、`@Modifying`、抓取策略、Native SQL | `references/jpa.md` |
| 获取或创建、扣余额库存、统计聚合、Redis 与 DB 一起改 | `references/concurrency-db-patterns.md` |
| 线程池、`CompletableFuture`、上下文传递、本地锁 | `references/concurrency.md` |
| 集合、字符串、`BigDecimal`、判等、异常、日志、日期加减 | `references/language-pitfalls.md` |
| 调第三方 HTTP 接口、超时、412 / 403 空响应 | `references/http-client.md` |
| 消除多层 if / else、策略模式、随机数 | `references/code-patterns.md` |
| 写测试、跑单个测试 | `references/testing.md` |
| 性能优化、连接池、GC 日志 | `references/performance.md` |

相关技能：循环查询与 IN 分批看 query-performance-safety；Redis 看 redis-safety；当前时间与时区看 time-zone-safety；租户隔离看 multi-tenant-safety；导出看 streaming-export-safety；长任务看 async-task-pattern；接口响应设计看 api-design-safety。

## 必须遵守

### 版本

- Java 8 项目不要写 `List.of`、`Stream.toList()`、`isBlank()`、`var`、`record`、文本块、`orTimeout`。
- 高版本 JDK 用 `-source 8 -target 8` 编译 `List.of` 能通过，到 Java 8 上才抛 `NoSuchMethodError`。要用 `--release 8`。

### Spring 代理与事务

- `this.method()` 不经过代理，`@Transactional` / `@Async` / `@Cacheable` / `@Validated` 全部失效且不报错。拆到另一个 Bean，或自注入。
- `private`、`final` 方法不能被代理。CGLIB 代理上调用 `final` 方法时，读到的注入字段是 `null`。
- 默认只有 `RuntimeException` 和 `Error` 回滚。写方法统一加 `@Transactional(rollbackFor = Exception.class)`。
- 事务内 catch 异常后不抛出，数据会照常提交；内层事务方法已抛过异常时，外层提交会抛 `UnexpectedRollbackException`。
- 事务里不做 HTTP / RPC、发消息、删缓存、大文件处理。前者占住连接，后者在回滚后无法撤销。放到提交之后。

### Bean 与循环依赖

- 不要用 `allow-bean-definition-overriding=true` 或 `allow-circular-references=true` 让启动通过。前者会让一个 Bean 静默覆盖另一个，后者掩盖职责划分问题。
- 新增 `@Bean` 方法或组件类前，先搜项目里有没有同名的类或 Bean。
- 用构造器注入。类有多个构造器时，要在注入用的那个上标 `@Autowired`。

### 接口入参

- `@RequestBody` 必须加 `@Valid`；嵌套对象和集合元素要再加一层 `@Valid`。
- 数量、金额、分页大小要写上下限。只写 `@NotNull` 时，负数会让扣减变成增加。
- DTO 里没有的字段会被静默丢弃，接口照样返回 200。加字段要沿链路逐层核对。

### SQL 与持久层

- 值一律用 `#{}`。`${}` 只用于列名、排序方向，且必须来自代码里的白名单。
- 集合参数为空时在 Java 里提前返回。不要用 `<if>` 跳过 `IN` 条件，否则查询、更新、删除的范围会变成全表。
- 按 id 查单条前先判 `null`：tk.mybatis 的 `Example` 会静默丢掉值为 `null` 的条件。
- 更新、删除要看影响行数。0 行表示不存在、无权限或状态已变，不能当成功。
- 扣减写成一条带条件的 SQL：`SET stock = stock - #{n} WHERE id = #{id} AND stock >= #{n}`，再查影响行数。
- 防重复靠唯一索引，「先查再插」只是为了给出友好提示。
- 循环里不查库；`IN` 超过 500 个参数要分批（经验值）。
- 列表和分页必须有确定的排序，排序字段可能重复时补上 `id`。

### 并发

- 线程池用有界队列、写明线程名和拒绝策略。不用 `Executors.newFixedThreadPool` / `newCachedThreadPool`。
- 换线程后事务、`ThreadLocal`、MDC、请求上下文都不在了，需要的值先取出来再传。
- 所有远程调用、`Future.get`、加锁都要有超时。

### 异常、日志与数值

- 不吞异常。降级返回空集合会把「服务挂了」伪装成「没有数据」，权限和金额相关的查询失败时必须报错。
- 异常对象放在日志最后一个参数：`log.error("支付失败 orderId={}", orderId, e)`。用占位符，不拼接字符串。
- 日志不输出密码、token、完整请求体。
- 金额用 `BigDecimal`，由字符串构造，比较用 `compareTo`，除法写明精度和舍入方式。
- 包装类型用 `Objects.equals` 比较。`Long` 与 `Integer` 永远不相等，`Map<Long, V>.get(1)` 恒为 `null`。

### DTO 与实体

- DTO 用 Lombok 或 `record`（Java 16+），不手写 getter / setter。
- `@Data` 加 `@Builder` 时还要加 `@NoArgsConstructor` 和 `@AllArgsConstructor`，否则 Jackson 无法反序列化。
- JPA Entity 不用 `@Data`：`equals` / `hashCode` / `toString` 会触发懒加载，也会让实体在集合里「丢失」。
- 接口不直接返回 Entity。

## 看到这些现象先怀疑什么

| 现象 | 优先怀疑 |
|---|---|
| `no qualifying bean of type X`，但类上明明有注解 | 同名 Bean 覆盖；包没被扫描到；条件装配没生效 |
| `ConflictingBeanDefinitionException`、`BeanDefinitionOverrideException` | 两个 Bean 重名 |
| `No default constructor found` | 多个构造器都没标 `@Autowired` |
| `Executing an update/delete query` | `@Modifying` 不在事务里，多半是自调用 |
| `UnexpectedRollbackException` | 内层事务方法抛的异常被外层 catch 了 |
| `current transaction is aborted`（仅 PostgreSQL） | 同一事务里 SQL 报错后又继续执行 |
| `@Async` 跑在调用方线程 | 自调用，或没有 `@EnableAsync` |
| `@Cacheable` 从不命中 | 自调用，或 key 里有未实现 `equals` 的对象 |
| `@TransactionalEventListener` 没执行 | 发布事件时没有事务 |
| 返回 200 但某个字段没更新 | DTO 缺字段；selective 更新跳过了 `null`；对象拷贝时类型不同 |
| 某个字段在自定义 SQL 里恒为 `null` | `resultMap` 或列清单漏了它 |
| 分页结果变少，或 `total` 等于当前页条数 | PageHelper 作用到了别的查询；转换 List 后丢了 `Page` |
| 批量更新的影响行数是 `-2147482646` | 用了 `ExecutorType.BATCH` |
| 第三方接口 GET 正常，POST 返回 412 / 403 空响应 | HTTP 客户端没发 `Content-Length`，或被 CDN / WAF 拦截 |

## 提交前检查

- [ ] 新增的 `@Transactional` / `@Async` / `@Cacheable` 方法是 `public`，且没有被同类方法直接调用
- [ ] 事务里没有远程调用、发消息、删缓存
- [ ] 每个写操作检查了影响行数，每个 `IN` 处理了空集合
- [ ] 新增字段已同步：表结构、Entity、XML 列清单与 `resultMap`、内部 DTO、入参、出参、对象拷贝、批量插入与 upsert 语句
- [ ] 新增的「先查再写」有唯一索引、条件更新或锁兜底
- [ ] 用到的 API 和语法不超过项目的 Java 版本
- [ ] 编译通过，相关测试实际跑过
