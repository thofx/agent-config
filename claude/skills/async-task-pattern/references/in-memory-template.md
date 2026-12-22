# 单实例异步任务模板（内存状态）

何时读：确定只有一个实例、任务丢了可以重来时，直接套用。多实例用 `db-task-table.md`。

以「商品查重」为例，每个租户同时只能有一个任务。Java 8 可用。

## 状态类

```java
public class TaskState {

    public enum Status { IDLE, RUNNING, SUCCESS, FAILED }

    private Status status = Status.RUNNING;
    private Integer total;
    private int processed;
    private String errorMessage;
    private final long startedAt = System.currentTimeMillis();
    private Long finishedAt;

    public static TaskState idle() {
        TaskState s = new TaskState();
        s.status = Status.IDLE;
        return s;
    }

    public synchronized boolean isRunning() {
        return status == Status.RUNNING;
    }

    public synchronized void progress(int processed, int total) {
        this.processed = processed;
        this.total = total;
    }

    public synchronized void succeed() {
        status = Status.SUCCESS;
        finishedAt = System.currentTimeMillis();
    }

    public synchronized void fail(String message) {
        status = Status.FAILED;
        errorMessage = message;
        finishedAt = System.currentTimeMillis();
    }

    public synchronized boolean finishedBefore(long time) {
        return status != Status.RUNNING && finishedAt != null && finishedAt < time;
    }

    // 返回只读快照，避免序列化到一半时工作线程又改了字段
    public synchronized Map<String, Object> snapshot() {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("status", status.name());
        m.put("processed", processed);
        m.put("total", total);
        m.put("errorMessage", errorMessage);
        m.put("startedAt", status == Status.IDLE ? null : startedAt);
        m.put("finishedAt", finishedAt);
        return m;
    }
}
```

## 服务

```java
public class DuplicateCheckService {

    private static final Logger log = LoggerFactory.getLogger(DuplicateCheckService.class);
    private static final long FINISHED_TTL_MS = 60 * 60 * 1000L;

    private final Map<Long, TaskState> states = new ConcurrentHashMap<>();
    private final Executor executor;
    private final DuplicateChecker checker;

    public DuplicateCheckService(Executor executor, DuplicateChecker checker) {
        this.executor = executor;
        this.checker = checker;
    }

    public Map<String, Object> trigger() {
        evictFinished();
        Long tenantId = TenantContext.getTenantId();
        TaskState created = new TaskState();
        TaskState current = states.compute(tenantId,
                (k, old) -> old != null && old.isRunning() ? old : created);
        if (current != created) {
            return current.snapshot();
        }
        try {
            executor.execute(() -> run(tenantId, created));
        } catch (RejectedExecutionException e) {
            created.fail("任务较多，请稍后再试");
        }
        return created.snapshot();
    }

    public Map<String, Object> status() {
        evictFinished();
        TaskState state = states.get(TenantContext.getTenantId());
        return (state == null ? TaskState.idle() : state).snapshot();
    }

    private void run(Long tenantId, TaskState state) {
        long start = System.currentTimeMillis();
        log.info("查重任务开始 tenantId={}", tenantId);
        try {
            TenantContext.setTenantId(tenantId);
            checker.check(state::progress);
            state.succeed();
            log.info("查重任务完成 tenantId={} 耗时={}ms", tenantId, System.currentTimeMillis() - start);
        } catch (BusinessException e) {
            log.warn("查重任务未完成 tenantId={} 原因={}", tenantId, e.getMessage());
            state.fail(e.getMessage());
        } catch (Throwable e) {
            log.error("查重任务失败 tenantId={}", tenantId, e);
            state.fail("处理失败，请联系管理员");
        } finally {
            TenantContext.clear();
        }
    }

    private void evictFinished() {
        long before = System.currentTimeMillis() - FINISHED_TTL_MS;
        states.values().removeIf(s -> s.finishedBefore(before));
    }
}
```

## 线程池

```java
@Configuration
public class TaskExecutorConfig {

    @Bean("duplicateCheckExecutor")
    public ThreadPoolTaskExecutor duplicateCheckExecutor() {
        ThreadPoolTaskExecutor executor = new ThreadPoolTaskExecutor();
        executor.setCorePoolSize(2);
        executor.setMaxPoolSize(2);
        executor.setQueueCapacity(20);
        executor.setThreadNamePrefix("dup-check-");
        executor.setRejectedExecutionHandler(new ThreadPoolExecutor.AbortPolicy());
        executor.setWaitForTasksToCompleteOnShutdown(true);
        executor.setAwaitTerminationSeconds(20);
        return executor;
    }
}
```

多处任务都要带上 MDC 等上下文时，用 `TaskDecorator` 统一处理，不要每个任务各写一遍：

```java
public class MdcTaskDecorator implements TaskDecorator {

    @Override
    public Runnable decorate(Runnable task) {
        // 在提交线程里取值
        Map<String, String> context = MDC.getCopyOfContextMap();
        return () -> {
            Map<String, String> previous = MDC.getCopyOfContextMap();
            if (context != null) {
                MDC.setContextMap(context);
            }
            try {
                task.run();
            } finally {
                if (previous != null) {
                    MDC.setContextMap(previous);
                } else {
                    MDC.clear();
                }
            }
        };
    }
}
```

`ThreadPoolTaskExecutor` 提交被拒时抛 `TaskRejectedException`，它是 `RejectedExecutionException` 的子类，上面的捕获能覆盖。

## 接口

- `POST /products/duplicate-check`：调用 `trigger()`，立即返回。
- `GET /products/duplicate-check/status`：调用 `status()`。没跑过返回 `IDLE`。

返回值按项目的响应风格包装。
