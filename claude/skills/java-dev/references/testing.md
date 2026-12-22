# 测试

沿用项目已有的测试框架和风格。新代码默认 JUnit 5 + Mockito + AssertJ；Java 8 只能用 Mockito 4 及以下。

## 选哪种测试

| 要验证的 | 用什么 |
|---|---|
| 业务分支、计算、异常 | 直接 `new XxxService(mock(...))`，不启动 Spring |
| SQL、索引、事务、唯一冲突 | 真实数据库，优先 Testcontainers |
| 动态 SQL 拼得对不对 | 解析 XML 后断言生成的 SQL，不连库 |
| 参数校验、JSON 字段、权限 | `MockMvc` 走完整 HTTP 层 |
| Bean 能否装配 | 一个 `@SpringBootTest` 的启动测试 |

```java
class OrderServiceTest {

    private final OrderMapper orderMapper = mock(OrderMapper.class);
    private final OrderService orderService = new OrderService(orderMapper);

    @Test
    @DisplayName("取消订单 - 状态已变化时报错")
    void cancel_whenStatusChanged_throws() {
        // given
        when(orderMapper.cancel(1L, OrderStatus.CREATED)).thenReturn(0);

        // when / then
        assertThatThrownBy(() -> orderService.cancel(1L))
                .isInstanceOf(BusinessException.class)
                .hasMessageContaining("状态");
    }
}
```

- 按 given / when / then 组织，一个测试只验证一个行为，名字写清场景和结果。
- 至少覆盖：正常、边界（空集合、0、上限）、失败分支。
- 修 Bug 先写能复现的测试，看到它失败再改。
- 不为了让测试通过而改断言。先判断是代码错还是需求变了。

## 单元测试发现不了的问题

- **Mock 掉 Mapper 的测试不能证明 SQL 正确。**
- **代理相关的问题**：直接 `new` 出来的对象没有代理，事务、异步、缓存是否生效测不出来。
- **JSON 边界**：测试里 `new` DTO 再传给 Service，不经过 Jackson。字段名不一致、缺无参构造器、字段类型是接口时，所有测试都绿，线上全部失败。为入参加一条真实 JSON 的反序列化测试。

## 数据库测试

- H2 的 PostgreSQL / MySQL 模式只模拟语法。以下行为与真实数据库不同：唯一冲突后 PostgreSQL 事务中止、MySQL 的快照读、字符串大小写比较、锁等待。涉及这些必须用真实数据库。
- 测试类加 `@Transactional` 会自动回滚，因此**提交后的回调不会执行**：`@TransactionalEventListener`、`afterCommit` 都测不到。这类测试不加 `@Transactional`，自己清理数据；或用 `TestTransaction.flagForCommit()` 加 `TestTransaction.end()`。
- 测试方法外层的事务会掩盖被测代码漏写 `@Transactional` 的问题。
- JPA 测试里先 `flush()` 再 `clear()`，否则读到的是缓存，没有真正执行 SQL。

不连库检查动态 SQL：

```java
class OrderMapperSqlTest {

    private static Configuration configuration;

    @BeforeAll
    static void parse() throws IOException {
        configuration = new Configuration();
        String resource = "mapper/OrderMapper.xml";
        try (InputStream in = Resources.getResourceAsStream(resource)) {
            new XMLMapperBuilder(in, configuration, resource, configuration.getSqlFragments()).parse();
        }
    }

    @Test
    void list_alwaysFiltersByCustomer() {
        Map<String, Object> params = new HashMap<>();
        params.put("customerId", 1L);
        params.put("status", null);

        String sql = configuration.getMappedStatement("com.example.order.OrderMapper.list")
                .getBoundSql(params).getSql().replaceAll("\\s+", " ");

        assertThat(sql).contains("customer_id = ?").doesNotContain("status = ?");
    }
}
```

适合守住「数据隔离条件任何参数组合下都在」这类规则。

## 并发测试

```java
@Test
void deduct_concurrently_neverOversells() throws Exception {
    int threads = 20;
    ExecutorService pool = Executors.newFixedThreadPool(threads);
    CountDownLatch start = new CountDownLatch(1);
    AtomicInteger success = new AtomicInteger();
    List<Future<?>> futures = new ArrayList<>();
    for (int i = 0; i < threads; i++) {
        futures.add(pool.submit(() -> {
            start.await();
            if (stockService.tryDeduct(1L, 1)) {
                success.incrementAndGet();
            }
            return null;
        }));
    }
    start.countDown();
    for (Future<?> future : futures) {
        // 取结果，否则线程里的异常会被忽略
        future.get(10, TimeUnit.SECONDS);
    }
    pool.shutdown();
    // 初始库存为 5
    assertThat(success.get()).isEqualTo(5);
}
```

连接池大小要不小于线程数，否则测到的是串行。异步结果用 Awaitility 或 `CountDownLatch` 等待，不用固定的 `Thread.sleep`。

## Mockito

- `when(...)` 的参数一旦有一个用匹配器，其余也要用：`when(m.find(eq(1L), any()))`。
- `any(String.class)` 不匹配 `null`，要匹配 `null` 用 `any()` 或 `isNull()`。
- 对 `spy` 用 `doReturn(x).when(spy).method()`，`when(spy.method())` 会真的执行一次。
- Boot 3.4 起 `@MockBean` 弃用，改用 `@MockitoBean`。每种 mock 组合都会新建一个 Spring 上下文，测试变慢时先查这里。

## 运行

```bash
# 编译
mvn -q compile

# 单个模块里的单个方法；-am 连同依赖模块一起构建
mvn test -pl order-service -am -Dtest='OrderServiceTest#cancel_whenStatusChanged_throws' \
    -Dsurefire.failIfNoSpecifiedTests=false

# 全部检查
mvn verify

# Gradle
./gradlew :order-service:test --tests 'OrderServiceTest'
```

- 多模块项目只写 `-pl` 不写 `-am`，用的是本地仓库里**旧的**依赖 jar，会出现与源码不符的失败或通过。
- 加了 `-am` 又指定 `-Dtest`，没有该测试的上游模块会报 `No tests were executed`，所以要带上最后那个参数。
- 看到 `Tests run: 0` 不算通过，检查类名是否以 `Test` 结尾，以及 JUnit 4 与 5 是否混用。
- 项目有 `mvnw` / `gradlew` 时优先用它。
