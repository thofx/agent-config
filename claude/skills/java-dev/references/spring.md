# Spring：代理、事务、Bean

目录：代理失效 / 事务 / 提交后再执行 / @Async / 循环依赖 / Bean 命名冲突 / 注入 / Auth Filter 降级

## 代理失效

`@Transactional`、`@Async`、`@Cacheable`、`@Validated`、`@Retryable` 都靠代理生效。不经过代理就等于没写，而且**不报错**。

| 写法 | 结果 |
|---|---|
| 同类里 `method()` / `this.method()` | 失效 |
| `private` 方法 | 失效 |
| `protected`、包级方法 | Spring 5（Boot 2.x）失效；Spring 6 的类代理上生效。统一写 `public` |
| `final` 方法或类 | 方法不被拦截，并且在代理对象上执行，注入的字段全是 `null` |
| 直接访问另一个 Bean 的字段 `other.repo` | 拿到代理对象上的 `null` |
| 自己 `new` 出来的对象 | 失效 |
| `@PostConstruct` 里调用本类的事务方法 | 失效，改用 `ApplicationRunner` 或 `ApplicationReadyEvent` |
| `@PostConstruct` 里把 `this` 注册到静态 Map | 之后拿到的是原始对象，注解全部失效 |

典型案例：批量删除循环调用本类的单条删除，全部失败，看起来像权限问题，实际是没有事务。

```java
@Service
public class ProductService {

    public void bulkDelete(List<Long> ids) {
        for (Long id : ids) {
            // 错误：this 调用不走代理，deleteProduct 没有事务，
            // 里面的 @Modifying 查询抛 "Executing an update/delete query"
            deleteProduct(id);
        }
    }

    @Transactional(rollbackFor = Exception.class)
    public void deleteProduct(Long id) {
        productSupplierRepository.deleteByProductId(id);
        productRepository.deleteById(id);
    }
}
```

修复，按优先级：

1. **拆到另一个 Bean**：批量入口放 `ProductBulkService`，注入 `ProductService` 调用。依赖方向清楚，首选。
2. **`TransactionTemplate`**：只有一小段需要事务时最直接，不依赖代理。
3. **自注入**：改动最小，适合已有的大类。

```java
@Autowired
@Lazy
private ProductService self;

public void bulkDelete(List<Long> ids) {
    for (Long id : ids) {
        self.deleteProduct(id);
    }
}
```

4. `AopContext.currentProxy()`：需要 `@EnableAspectJAutoProxy(exposeProxy = true)`，并且让业务代码依赖 AOP，尽量不用。

先想清楚批量方法要「全部成功或全部失败」还是「逐条独立」。前者直接在批量方法上加 `@Transactional`，内部自调用就没有问题。

检查清单：

- [ ] 同类内部调用的方法，是否依赖自己身上的注解生效
- [ ] 循环里逐条开事务时，是否通过代理调用
- [ ] `@Async` 方法是否由别的 Bean 调用
- [ ] 看到 `Executing an update/delete query`，先查自调用

## 事务

**回滚规则。** 默认受检异常不回滚：方法抛出 `IOException`，前面的写入照样提交。写方法统一加 `rollbackFor = Exception.class`。

**catch 的两种后果：**

- 本方法 catch 后不抛：事务照常提交，留下写了一半的数据。
- 内层 `@Transactional` 方法（默认 `REQUIRED`）抛异常，外层 catch 后继续：整个事务已被标记为只能回滚，外层提交时抛 `UnexpectedRollbackException`，外层自己的写入也没了。

确实要「内层失败不影响外层」时，内层用 `REQUIRES_NEW`。它会**再占一个连接**：并发线程数达到连接池大小时，所有线程都拿着第一个连接等第二个，互相等死。不要在高并发路径上用。

**事务里不做慢操作。** HTTP / RPC 调用期间一直占着数据库连接和行锁，下游变慢会拖垮整个连接池。顺序是：先远程调用取数，再开事务写库；或先写「处理中」状态并提交，再远程调用，最后用第二个事务更新结果。第二种要考虑中途宕机，需要有任务扫描超时的「处理中」记录。

**其他：**

- `readOnly = true` 不保证能拦住写操作，取决于驱动和数据库。
- 多数据源时要写明 `@Transactional("事务管理器名")`，否则只管主库。
- 事务里新开的线程、`parallelStream` 不在同一个事务里。
- 锁要包住事务，而不是在事务里释放。在 `@Transactional` 方法里 `unlock()` 时事务还没提交，下一个线程会读到旧数据。

## 提交后再执行

发消息、删缓存、触发异步任务、通知外部系统，都要等提交成功。提交前做会有两个问题：回滚了撤不回来；消费方先跑，查不到这条数据。

```java
public final class AfterCommit {

    private AfterCommit() {
    }

    /**
     * 有事务时等提交成功后执行，没有事务时立即执行
     */
    public static void run(Runnable task) {
        if (!TransactionSynchronizationManager.isActualTransactionActive()) {
            task.run();
            return;
        }
        TransactionSynchronizationManager.registerSynchronization(new TransactionSynchronization() {
            @Override
            public void afterCommit() {
                task.run();
            }
        });
    }
}
```

也可以用 `@TransactionalEventListener`，默认阶段就是 `AFTER_COMMIT`。两者的行为差异：

| 情况 | `@TransactionalEventListener` | 手动注册 `afterCommit` |
|---|---|---|
| 没有事务 | 事件被**静默丢弃**，除非设 `fallbackExecution = true` | 上面的工具类会立即执行 |
| 回调抛异常 | 只记日志，调用方无感知 | 抛给调用方，但数据**已经提交** |

- 回调里的异常要自己 catch 并记日志，否则接口报错，用户重试就会重复提交。
- 回调里写库必须用 `REQUIRES_NEW`。默认的 `REQUIRED` 会加入已经提交的事务，写入不保证落库：是否成功取决于连接的自动提交设置，JPA 下通常直接丢失。Spring 6.1 起，监听方法上的 `@Transactional` 只允许 `REQUIRES_NEW` 或 `NOT_SUPPORTED`，否则启动失败。
- 回调仍在原线程同步执行，慢操作要交给线程池。
- 提交后、执行前进程宕机，这次动作会丢。必须送达时用**本地消息表**：在同一事务里写一条待发送记录，由定时任务扫描发送，消费方做幂等。

## @Async

- 没有 `@EnableAsync` 时静默变成同步执行。写公共组件时不要假设宿主已开启，直接用自己的线程池更可靠。
- Boot 默认的执行器核心线程 8、**队列无界**，最大线程数不起作用，任务堆积时会耗尽内存。
- 容器里一旦有自定义的 `Executor` Bean，Boot 就不再创建默认执行器。只有一个线程池 Bean 时，所有没写名字的 `@Async` 会跑到它上面，例如导出专用的池；有多个又没有叫 `taskExecutor` 的，会退化成每次新建线程。**始终写 `@Async("线程池名")`**。
- 返回 `void` 时异常只进日志，调用方不知道。需要结果就返回 `CompletableFuture`。
- 新线程没有事务、`ThreadLocal`、请求上下文，见 `concurrency.md`。
- 在事务里触发 `@Async`，异步线程可能先于提交执行，查不到数据。放到提交之后。

## 循环依赖

Boot 2.6+ 默认禁止，启动报 `BeanCurrentlyInCreationException`。从大 Service 拆出子 Service 时最常见：子服务又回调父服务。

| 处理方式 | 何时用 |
|---|---|
| 把双方都要用的逻辑提取到第三个类 | 首选。纯计算做成工具类，要查库就做成 `XxxHelper` / `XxxManager` 组件 |
| 把方法移到真正拥有这些数据的一方 | 依赖方向本来就画反了 |
| 发布事件，由对方监听 | 对方只是「顺带要做点事」，不需要返回值 |
| 参数传入 `Function` 回调 | 只有一两处调用，方法很小 |
| `@Lazy` 或 `ObjectProvider` | 应急，或依赖确实可选。要写注释说明原因 |

```java
// 错误：拆分后子服务又依赖父服务
@Service
@RequiredArgsConstructor
public class ReportInvoiceService {
    private final ReportService reportService;
}

// 正确：两边都依赖提取出来的组件
@Component
@RequiredArgsConstructor
public class CustomerScopeHelper {
    private final CustomerMapper customerMapper;

    public List<Long> resolveCustomerIds(Long groupId) {
        return customerMapper.selectIdsByGroup(groupId);
    }
}
```

不要打开 `spring.main.allow-circular-references`。它对构造器注入的循环无效；对带 `@Async` 的 Bean，即使打开也可能启动失败。

## Bean 命名冲突

默认 Bean 名是类名首字母小写；开头连续两个大写字母时保持原样，`URLService` 的 Bean 名就是 `URLService`。`@Bean` 默认用方法名，`@MapperScan` 用接口名。

| 冲突类型 | 未开 overriding（Boot 2.1+ 默认） | 开了 overriding |
|---|---|---|
| 两个包下有同名的组件类 | `ConflictingBeanDefinitionException` | **照样报错**，开关无效 |
| `@Bean` 与组件类同名，类型不同 | `BeanDefinitionOverrideException` | 组件类被静默覆盖，注入处报 `no qualifying bean of type X` |

第二种最难查：报错说找不到 Bean，根因却是命名覆盖。

```java
// 错误：方法名与业务类的默认 Bean 名相同
@Configuration
public class AsyncConfig {
    @Bean
    public Executor priceUpdateExecutor() {
        return new ThreadPoolTaskExecutor();
    }
}

@Service
public class PriceUpdateExecutor {
}
```

```java
// 正确：线程池的名字体现它是线程池，业务类不动
@Bean
public ThreadPoolTaskExecutor priceUpdateThreadPool() {
    ThreadPoolTaskExecutor executor = new ThreadPoolTaskExecutor();
    executor.setThreadNamePrefix("price-update-");
    return executor;
}
```

两个组件类同名时，优先改类名，其次显式指定 `@Service("adminOrderService")`。多模块合成单体部署时最容易撞名，单独启动每个模块都正常。Mapper 接口同样会撞，类名带上业务域前缀。

命名约定：

| 类型 | 后缀 |
|---|---|
| 业务组件 | `Service` / `Manager` / `Executor`（「执行器」是业务概念时） |
| 线程池 | `ThreadPool` / `TaskExecutor` |
| 配置 | `Config` / `Properties` |
| 数据源 | `DataSource` / `JdbcTemplate` |
| HTTP 客户端 | `RestTemplate` / `HttpClient` |
| 消息 | `ListenerContainer` / `Template` |

排查：

```bash
# 同名的类
find . -name '*.java' -not -path '*/target/*' -printf '%f\n' | sort | uniq -d

# 方法名或显式名字与某个 Bean 撞名
grep -rnE 'priceUpdateExecutor|class PriceUpdateExecutor' --include='*.java' .

# 看 Bean 的注册和覆盖过程，加到启动参数
# --logging.level.org.springframework.beans.factory=DEBUG
```

检查清单：

- [ ] 新增组件类时，项目里（含其他模块）没有同名类
- [ ] 新增 `@Bean` 时，没有以它的方法名命名的组件类
- [ ] 报 `no qualifying bean` 时，先查重名，再查扫描包和条件注解
- [ ] 历史上为应急打开的 overriding 开关，修复根因后已移除

## 注入

- 用构造器注入，配合 `@RequiredArgsConstructor` 和 `final` 字段。
- **Lombok 默认不把字段上的 `@Qualifier`、`@Lazy` 复制到构造器参数**，写了等于没写。在项目根目录的 `lombok.config` 里加：

```
lombok.copyableAnnotations += org.springframework.beans.factory.annotation.Qualifier
lombok.copyableAnnotations += org.springframework.context.annotation.Lazy
```

  不方便改配置时，就手写构造器。不要依赖「字段名恰好等于 Bean 名」来选择 Bean，改个字段名就会注错。
- 为测试多加一个构造器后，要在生产用的那个上标 `@Autowired`，否则启动报 `No default constructor found`。
- `Map<String, Handler>`、`List<Handler>` 可以直接注入全部实现，不用自己写注册表。

## Auth Filter 降级

公开接口允许匿名访问时，带着无效、过期或不完整的 token 应当**降级为匿名**，不能返回 401 / 403。否则登录过期的用户反而打不开匿名用户能看的页面。

正确的分工是：Filter 只负责「能识别就写入身份」，是否必须登录由授权规则决定。

```java
@Override
protected void doFilterInternal(HttpServletRequest request, HttpServletResponse response,
                                FilterChain chain) throws ServletException, IOException {
    String token = resolveToken(request);
    if (token != null) {
        try {
            SecurityContextHolder.getContext().setAuthentication(tokenService.parse(token));
        } catch (InvalidTokenException e) {
            // 不在这里拒绝：公开接口按匿名继续，受保护接口由授权规则返回 401
            SecurityContextHolder.clearContext();
            log.debug("token 无效，按匿名处理: {}", e.getMessage());
        }
    }
    chain.doFilter(request, response);
}
```

- 只降级「token 本身无效」。认证服务、Redis 不可用时要返回 5xx，不能当成匿名，否则一次故障会让所有人看起来都掉了登录。
- 受保护接口缺少或失效的身份返回 401，已登录但没权限返回 403。前端靠 401 触发刷新 token。
- 测试覆盖四种组合：公开 / 受保护接口，分别带有效 / 无效 token。
