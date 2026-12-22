# 在线 DDL

在表较大（百万行以上，经验值）或读写频繁时使用。先在同版本、数据量接近的测试库上执行一遍，记录耗时。

## 共同原则

- 锁表事故多数不是 DDL 本身慢，而是 **DDL 在等锁**：前面有一个没提交的长事务，DDL 排队，后面所有查询又排在 DDL 后面，整张表不可用。所以必须设锁等待超时，执行前先看有没有长事务。
- 改列名、改类型、删列会让正在运行的旧代码报错。分步做：加新列 → 代码双写 → 回填历史数据 → 切换读取 → 停写旧列 → 删旧列，跨多次发布完成。
- 加字段先于代码上线，删字段晚于代码上线。

## PostgreSQL

```sql
-- 执行前：找出运行时间长的事务
SELECT pid, state, now() - xact_start AS duration, left(query, 80) AS query
FROM pg_stat_activity
WHERE xact_start IS NOT NULL AND pid <> pg_backend_pid()
ORDER BY xact_start;

-- 拿不到锁就在 3 秒后放弃，稍后重试，不拖住别的查询
SET lock_timeout = '3s';
ALTER TABLE orders ADD COLUMN note text;
```

| 操作 | 说明 |
|---|---|
| 加列，带常量默认值 | 11+ 不重写表；`now()` 也只计算一次。`random()`、`gen_random_uuid()` 这类易变函数仍会重写全表 |
| 加索引 | `CREATE INDEX CONCURRENTLY`，不阻塞写入 |
| 换索引 | 先建新的，再 `DROP INDEX CONCURRENTLY` 旧的，中间不能没有索引 |
| 加 `NOT NULL` | 直接加会全表扫描并锁表，用下面的分步写法（12+） |
| 加外键、CHECK | 先 `NOT VALID`，再 `VALIDATE CONSTRAINT` |
| 改列类型 | 多数会重写全表并锁住读写；放宽 `varchar` 长度、`varchar` 改 `text` 不会 |

**CONCURRENTLY 的限制**

- 不能放在事务里。迁移工具里单独放一个文件并关闭事务：Flyway 建同名的 `V2__xxx.sql.conf`，内容为 `executeInTransaction=false`；Liquibase 用 `runInTransaction="false"`。
- **Flyway 默认的事务级锁会让它一直等下去**（Flyway 10 + PostgreSQL 16 实测）：Flyway 自己的连接处于 `idle in transaction`，`CONCURRENTLY` 又要等它结束。需要设 `flyway.postgresql.transactional.lock=false`。
- 失败后会留下一个 `INVALID` 索引，不能用于查询，但仍拖慢写入；唯一索引还可能继续拦截重复值。加 `IF NOT EXISTS` 重跑会直接跳过它，误以为成功。执行后检查，有就先删除再重建：

```sql
SELECT c.relname
FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
WHERE NOT i.indisvalid;
```

- 分区表的父表不支持，要在每个分区上分别并发创建，再在父表上普通创建。
- 会等待更早的事务结束，有长事务时会一直不返回。

**分步加 NOT NULL**

```sql
ALTER TABLE orders ADD CONSTRAINT ck_orders_status CHECK (status IS NOT NULL) NOT VALID;
-- 只加较弱的锁，不阻塞读写
ALTER TABLE orders VALIDATE CONSTRAINT ck_orders_status;
-- 已有校验过的约束，不再扫描全表
ALTER TABLE orders ALTER COLUMN status SET NOT NULL;
ALTER TABLE orders DROP CONSTRAINT ck_orders_status;
```

**已经堵住了**：用 `SELECT pid, pg_blocking_pids(pid), left(query, 80) FROM pg_stat_activity WHERE cardinality(pg_blocking_pids(pid)) > 0;` 找到源头。先 `pg_cancel_backend(pid)`，不行再 `pg_terminate_backend(pid)`，并先确认那是什么业务。

## MySQL（InnoDB）

DDL 会隐式提交当前事务，不能回滚。元数据锁的等待时间 `lock_wait_timeout` 默认一年，执行前先改小：

```sql
SET SESSION lock_wait_timeout = 5;
ALTER TABLE orders ADD COLUMN note varchar(20), ALGORITHM=INSTANT;
ALTER TABLE orders ADD INDEX idx_orders_status (status), ALGORITHM=INPLACE, LOCK=NONE;
```

| 操作 | 8.0 支持情况 |
|---|---|
| 加列 | 8.0.12+ `INSTANT`；8.0.29 之前只能加在最后 |
| 删列 | 8.0.29+ `INSTANT` |
| 加二级索引 | `INPLACE`，允许读写 |
| `VARCHAR` 加长 | `INPLACE`，前提是长度字节数不变：从 255 字节以内跨到 256 字节以上只能 `COPY`。utf8mb4 每字符按 4 字节算，`varchar(50)` 改 `varchar(300)` 就会跨过 |
| 改列类型 | 只能 `COPY`，期间不能写入 |

- 一张表最多 64 次 `INSTANT` 加删列，超出后报错，需要重建表。
- `INPLACE` 期间不锁表，但从库是串行回放，可能产生明显延迟。
- 只能 `COPY` 的大表，用 `gh-ost` 或 `pt-online-schema-change`，先确认触发器、外键和磁盘空间（需要约一倍的表大小）。

## 执行后

核对表结构、索引有效、应用日志没有新错误、主从延迟恢复。大量回填后，PostgreSQL 执行 `ANALYZE`，避免执行计划用旧的统计信息。
