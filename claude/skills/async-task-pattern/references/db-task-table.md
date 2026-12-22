# 数据库任务表：防重、抢占、心跳、恢复

何时读：多实例部署、任务不能丢，或需要重试与历史记录时。

## 表结构（PostgreSQL）

```sql
CREATE TABLE async_task (
    id            VARCHAR(32)  PRIMARY KEY,
    tenant_id     BIGINT       NOT NULL,
    user_id       BIGINT       NOT NULL,
    task_type     VARCHAR(50)  NOT NULL,
    biz_key       VARCHAR(100) NOT NULL,
    status        VARCHAR(20)  NOT NULL,
    total         BIGINT,
    processed     BIGINT       NOT NULL DEFAULT 0,
    result_key    VARCHAR(500),
    error_message VARCHAR(500),
    attempt       INT          NOT NULL DEFAULT 0,
    worker_id     VARCHAR(64),
    heartbeat_at  TIMESTAMPTZ,
    created_at    TIMESTAMPTZ  NOT NULL,
    finished_at   TIMESTAMPTZ
);

-- 同一业务同时只能有一个未结束的任务；结束后可以再建
CREATE UNIQUE INDEX uk_async_task_active
    ON async_task (tenant_id, task_type, biz_key)
    WHERE status IN ('PENDING', 'RUNNING');
```

- SQLite 同样支持部分唯一索引。
- MySQL 没有部分索引，用生成列代替，结束后列值为 NULL，唯一索引允许多个 NULL：

```sql
ALTER TABLE async_task
    ADD COLUMN active_key VARCHAR(200) GENERATED ALWAYS AS (
        CASE WHEN status IN ('PENDING', 'RUNNING')
             THEN CONCAT(tenant_id, ':', task_type, ':', biz_key) END
    ) STORED,
    ADD UNIQUE KEY uk_async_task_active (active_key);
```

- `result_key` 存对象存储的 key，不存完整 URL（见 storage-url-safety）。

## 提交

1. 直接 `INSERT`，不要先查再插。
2. 唯一冲突说明已有任务在跑，查出来返回它的 ID。PostgreSQL 用 `ON CONFLICT DO NOTHING` 看影响行数，避免异常让事务失效。
3. 查的时候那个任务可能刚好结束，查不到就重新插入一次。
4. 事务提交后再把任务交给线程池。

```java
public void submitAfterCommit(String taskId) {
    if (!TransactionSynchronizationManager.isSynchronizationActive()) {
        launcher.launch(taskId);
        return;
    }
    TransactionSynchronizationManager.registerSynchronization(new TransactionSynchronization() {
        @Override
        public void afterCommit() {
            launcher.launch(taskId);
        }
    });
}
```

`afterCommit` 里抛出的异常不会回滚已提交的数据。线程池拒绝时要把任务改成 FAILED，或保留 PENDING 等定时扫描捡起。`afterCommit` 里如果还要写库，要用新事务（`REQUIRES_NEW`）。

## 抢占

```sql
UPDATE async_task
SET status = 'RUNNING', worker_id = :workerId, attempt = attempt + 1, heartbeat_at = now()
WHERE id = :id AND status = 'PENDING';
```

影响 1 行才执行，0 行说明别的实例已经拿走。这个写法不依赖 `SKIP LOCKED`，各种数据库都能用。

执行者要知道自己是第几次尝试，后面写结果时用。PostgreSQL 可加 `RETURNING attempt`，其他数据库抢到后再查一次。

## 心跳与进度

```sql
UPDATE async_task
SET processed = :processed, total = :total, heartbeat_at = now()
WHERE id = :id AND status = 'RUNNING' AND worker_id = :workerId AND attempt = :attempt;
```

影响 0 行说明任务已被取消或被判死，执行者应立即停止。这同时就是取消的检查点：用户取消时把状态改成 CANCELLED，执行者下一次心跳会发现。

单批耗时可能超过心跳超时的，用独立的定时线程只更新 `heartbeat_at`。注意这种心跳只说明进程活着，卡在一次远程调用里的任务仍要靠总时长上限处理。

## 结束

```sql
UPDATE async_task
SET status = 'SUCCESS', result_key = :resultKey, finished_at = now()
WHERE id = :id AND status = 'RUNNING' AND worker_id = :workerId AND attempt = :attempt;
```

影响 0 行时放弃结果，并删掉刚上传的文件。

## 恢复僵尸任务

定时执行，每次限制条数。可重试的任务重新排队：

```sql
UPDATE async_task
SET status = 'PENDING', worker_id = NULL
WHERE status = 'RUNNING' AND heartbeat_at < :deadline AND attempt < :maxAttempts;
```

用完次数的判失败：

```sql
UPDATE async_task
SET status = 'FAILED', error_message = '任务中断，请重试', finished_at = now()
WHERE status = 'RUNNING' AND heartbeat_at < :deadline AND attempt >= :maxAttempts;
```

- 重新排队后要有定时扫描来捡 PENDING。只靠提交时触发的系统，直接判失败更简单。
- `:deadline` 用数据库时间计算，避免各实例时钟不一致。
- 排队太久没人执行的 PENDING 也要处理，例如进程在插入后、提交线程池前被杀。

## 清理

- 已结束的任务按保留期（经验值 7~30 天）分批删除，同时删结果文件。
- 查询接口必须带 `tenant_id` 和 `user_id` 条件，任务 ID 不可猜测不等于有权限。
