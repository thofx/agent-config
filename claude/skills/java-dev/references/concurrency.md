# 线程池、CompletableFuture 与上下文

## 线程池

| 不要用 | 原因 |
|---|---|
| `Executors.newFixedThreadPool` / `newSingleThreadExecutor` | 队列无界，任务堆积后内存耗尽 |
| `Executors.newCachedThreadPool` | 线程数无上限，抛 `unable to create new native thread` |
| `maximumPoolSize = Integer.MAX_VALUE` | 同上 |
| `new Thread(...).start()` | 没有上限，没有名字，停机时不受控 |

**线程只有在队列满后才会超过核心数。** 核心 2、最大 50、队列 10000 的池，实际只有 2 个线程在工作。要么把核心数直接设成需要的并发，要么用小队列。

参数起点（经验值，最终以压测为准）：

| 任务类型 | 核心线程数 | 最大线程数 | 队列 |
|---|---|---|---|
| CPU 密集 | CPU 核数 | CPU 核数 + 1 | 几百 |
| I/O 密集 | CPU 核数 × 2 | CPU 核数 × 4 | 几十到几百 |

- 访问数据库的任务，并发数不能超过连接池大小，还要给普通请求留出连接。
- 访问第三方接口的任务，按对方的限流来定。
- 队列长度按「能接受的最长等待时间 ÷ 单个任务耗时 × 线程数」估算。
- 容器里的 `availableProcessors()` 取决于 CPU 限额，限 1 核时算出来的线程数可能太小，给一个下限。
- 不同业务用不同的池，慢任务不要和核心流程共用。

反面例子：核心数写成「CPU 核数 × 20」，16 核机器常驻 320 个线程；队列 100000 加 `CallerRunsPolicy`，拒绝策略几乎不会触发，出问题时内存先满。

```java
@Bean
public ThreadPoolTaskExecutor reportThreadPool() {
    ThreadPoolTaskExecutor executor = new ThreadPoolTaskExecutor();
    executor.setCorePoolSize(4);
    executor.setMaxPoolSize(8);
    executor.setQueueCapacity(100);
    executor.setThreadNamePrefix("report-");
    executor.setRejectedExecutionHandler(new ThreadPoolExecutor.AbortPolicy());
    // 停机时先等已提交的任务做完
    executor.setWaitForTasksToCompleteOnShutdown(true);
    executor.setAwaitTerminationSeconds(30);
    return executor;
}
```

拒绝策略：

| 策略 | 行为 | 何时用 |
|---|---|---|
| `AbortPolicy` | 抛 `RejectedExecutionException` | 默认选择。调用方要捕获，把已写入的「处理中」状态改回来，并提示稍后重试 |
| `CallerRunsPolicy` | 提交任务的线程自己执行 | 不能丢、可以变慢。不要用在 Web 请求线程提交长任务的场景。线程池关闭后任务会被**静默丢弃** |
| `DiscardPolicy` | 静默丢弃 | 只用于丢了也有别的机制补上的任务 |
| `DiscardOldestPolicy` | 丢弃最早的任务 | 只关心最新状态的场景 |

其他：

- `submit()` 的异常存在 `Future` 里，不调 `get()` 就永远看不到。不关心结果时用 `execute()`，并在任务里自己 catch 记日志。
- `scheduleAtFixedRate` 的任务抛一次异常，后续调度**全部停止**且没有日志。循环任务的最外层必须 catch。
- 任务里又向**同一个池**提交子任务并等待结果，池满时互相等死。子任务用另一个池。
- 捕获 `InterruptedException` 后要 `Thread.currentThread().interrupt()` 并退出，它通常是停机信号，不要当错误继续循环。

## CompletableFuture

始终传入自己的线程池。不传时用公共的 `ForkJoinPool`，与 `parallelStream` 共享，被一个慢调用占满后影响全局。

### 超时

| 方式 | 版本 | 超时后 |
|---|---|---|
| `get(timeout, unit)` | 8 | 本次抛 `TimeoutException`，Future 状态不变，可以再取 |
| `orTimeout` | 9 | Future 变成异常完成；`join()` 抛 `CompletionException`，`get()` 抛 `ExecutionException`，原因都是 `TimeoutException` |
| `completeOnTimeout` | 9 | Future 用默认值正常完成 |

- `orTimeout` 和 `completeOnTimeout` 修改并返回**原来那个** Future，不是副本。
- 三种方式都**不会停止**正在执行的任务，`cancel(true)` 也不会中断线程。任务内部的 HTTP、SQL 要有自己的超时，否则线程照样被占住。
- 选择：要继续等用 `get`；有合理的默认值用 `completeOnTimeout`；否则用 `orTimeout`。

Java 8 没有后两个方法，用一个调度线程实现：

```java
public final class Futures {

    private static final ScheduledThreadPoolExecutor TIMER = new ScheduledThreadPoolExecutor(1, r -> {
        Thread t = new Thread(r, "future-timeout");
        t.setDaemon(true);
        return t;
    });

    static {
        TIMER.setRemoveOnCancelPolicy(true);
    }

    private Futures() {
    }

    /**
     * 等价于 Java 9 的 orTimeout：超时后 future 以 TimeoutException 异常完成
     */
    public static <T> CompletableFuture<T> orTimeout(CompletableFuture<T> future, long timeout, TimeUnit unit) {
        ScheduledFuture<?> timer = TIMER.schedule(
                () -> future.completeExceptionally(new TimeoutException("超时 " + timeout + " " + unit)),
                timeout, unit);
        future.whenComplete((value, error) -> timer.cancel(false));
        return future;
    }
}
```

需要默认值时接上 `.exceptionally(e -> defaultValue)`，但先记日志。

### 批量调用

```java
List<CompletableFuture<Price>> futures = ids.stream()
        .map(id -> CompletableFuture.supplyAsync(() -> priceClient.query(id), pricePool))
        .collect(Collectors.toList());
try {
    // 所有任务共用 2 秒，而不是每个任务各等 2 秒
    CompletableFuture.allOf(futures.toArray(new CompletableFuture[0])).get(2, TimeUnit.SECONDS);
} catch (TimeoutException e) {
    log.warn("部分价格查询超时, total={}", ids.size());
} catch (ExecutionException e) {
    log.warn("部分价格查询失败", e.getCause());
} catch (InterruptedException e) {
    Thread.currentThread().interrupt();
    throw new IllegalStateException("查询被中断", e);
}
List<Price> prices = futures.stream()
        .filter(f -> f.isDone() && !f.isCompletedExceptionally())
        .map(CompletableFuture::join)
        .collect(Collectors.toList());
```

- `supplyAsync(...)` 后面直接 `.join()` 再处理下一个，等于串行。先全部提交，再统一等待。
- 两段写在同一条 Stream 链里（`map(supplyAsync).map(join)`）也是串行，因为 Stream 逐个元素求值。
- `exceptionally` / `handle` 收到的异常可能包了一层 `CompletionException`，判断类型前先取 `getCause()`。
- 结果缺失时要让调用方知道，不能把部分结果当成全部。

## 上下文传递

`ThreadLocal`、MDC、`RequestContextHolder`、`SecurityContextHolder`、事务都绑定在线程上。

- 首选：提交任务前把需要的值取成局部变量，作为参数传入。
- 需要整体传递时用 `TaskDecorator`：

```java
executor.setTaskDecorator(task -> {
    Map<String, String> submitted = MDC.getCopyOfContextMap();
    return () -> {
        Map<String, String> previous = MDC.getCopyOfContextMap();
        restore(submitted);
        try {
            task.run();
        } finally {
            // 还原而不是清空：CallerRunsPolicy 会让任务跑在提交线程上，清空会破坏它自己的上下文
            restore(previous);
        }
    };
});
```

```java
private static void restore(Map<String, String> context) {
    if (context == null) {
        MDC.clear();
    } else {
        MDC.setContextMap(context);
    }
}
```

- `InheritableThreadLocal` 只在创建线程时复制一次，线程池里会读到别人的旧值。用 TransmittableThreadLocal 时也必须包装线程池或任务，否则同样是旧值。
- 不要把 `HttpServletRequest` 传给异步线程，请求结束后容器会回收并复用它。
- 自己写的 `ThreadLocal` 在 `finally` 里 `remove()`。线程会复用，残留值会串到下一个用户的请求。

## 线程安全

- `synchronized`、`ReentrantLock` 只在单个进程内有效，多实例部署时要用数据库条件更新、唯一索引或分布式锁。
- `ConcurrentHashMap` 的单个方法是原子的，`if (!map.containsKey(k)) map.put(k, v)` 不是。用 `computeIfAbsent` / `merge`。
- `computeIfAbsent` 的函数执行时会锁住所在的桶，不要在里面查库或调接口，也不要再改同一个 map。Java 8 里即使 key 已存在也会加锁，热点读取先 `get` 一次。
- `SimpleDateFormat` 不能共享，会解析出错误日期。用 `DateTimeFormatter`。
- Spring Bean 默认是单例，不要用成员变量保存请求级的数据。
- 本地缓存用 Caffeine 并设上限和过期时间。`static Map` 只增不减就是内存泄漏，key 来自用户输入时更严重。
- 优先用不可变对象在线程间传递数据。
