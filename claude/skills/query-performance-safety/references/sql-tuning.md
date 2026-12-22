# SQL 调优细节

示例表：`orders(id, tenant_id, order_no, status, amount, create_time, deleted)`，索引 `(tenant_id, status, create_time, id)`。

## 1. 游标分页

```sql
-- PostgreSQL：行值比较能直接用上联合索引
SELECT id, order_no, amount, create_time
FROM orders
WHERE tenant_id = :tenantId AND status = :status
  AND (create_time, id) < (:lastTime, :lastId)
ORDER BY create_time DESC, id DESC
LIMIT 20;

-- MySQL 8：行值比较不会作为索引范围条件（实测只用到前两列），要展开写
SELECT id, order_no, amount, create_time
FROM orders
WHERE tenant_id = :tenantId AND status = :status
  AND create_time <= :lastTime
  AND (create_time < :lastTime OR id < :lastId)
ORDER BY create_time DESC, id DESC
LIMIT 20;
```

- 第一页不带游标条件。游标返回给前端时，时间精度不能丢（毫秒、微秒截断会漏行）。
- 排序列可空时，NULL 不参与比较，会漏行。先改成非空列。
- 必须保留页码时，用延迟关联减少回表：先在索引上分页取 id，再按 id 取整行。它只降低常数，不改变 OFFSET 的增长趋势。

## 2. count

```sql
-- 多个 count 合并成一次扫描；CASE 写法各数据库通用
SELECT COUNT(*) AS total,
       COALESCE(SUM(CASE WHEN status = :paid THEN 1 ELSE 0 END), 0) AS paid_count,
       COALESCE(SUM(CASE WHEN status = :refunded THEN 1 ELSE 0 END), 0) AS refunded_count
FROM orders
WHERE tenant_id = :tenantId;

-- 只需要显示「10000+」：数到上限就停
SELECT COUNT(*) FROM (
    SELECT 1 FROM orders WHERE tenant_id = :tenantId LIMIT 10001
) t;
```

- 没有匹配行时 `SUM` 返回 NULL，要加 `COALESCE`。
- PostgreSQL 可写 `COUNT(*) FILTER (WHERE status = 1)`，MySQL 没有这个语法。
- 只统计少数几个状态、且每个状态命中行很少时，分开走索引可能更快，用 `EXPLAIN` 比较。
- 分页插件自动生成的 count 会带上不影响行数的 LEFT JOIN。慢的时候手写 count 语句。

## 3. 递归查询的边界

```sql
-- PostgreSQL 14+：CYCLE 子句判环
WITH RECURSIVE t(id, depth) AS (
    SELECT id, 1 FROM category WHERE id = :rootId AND tenant_id = :tenantId
    UNION ALL
    SELECT c.id, t.depth + 1
    FROM category c JOIN t ON c.parent_id = t.id
    WHERE c.tenant_id = :tenantId AND t.depth < 10
) CYCLE id SET is_cycle USING path
SELECT id, depth FROM t WHERE NOT is_cycle LIMIT 5000;
```

- 只查 id、不带 depth 等列时，`UNION`（去重）遇到环也会自己停下。**加了 depth 列后每行都不同，去重失效**，必须靠深度条件或判环。
- 起始和递归两部分都要写租户条件。
- MySQL 8 没有 `CYCLE`，用深度条件兜底；超过 `cte_max_recursion_depth`（默认 1000）会报错 3636。

## 4. 大批量更新与删除

一条语句改几十万行，会长时间持锁、拖慢主从复制，失败时整体回滚。分批提交，每批 1000~5000 行（经验值）。

```sql
-- PostgreSQL：DELETE 不支持 LIMIT，用子查询
DELETE FROM orders
WHERE id IN (
    SELECT id FROM orders
    WHERE create_time < :before
    ORDER BY id
    LIMIT 5000
);

-- MySQL：直接用 LIMIT，要带 ORDER BY。IN 子查询里写 LIMIT 会报错 1235
DELETE FROM orders
WHERE create_time < :before
ORDER BY id
LIMIT 5000;
```

```java
// 每批一个独立事务。写成同类里的 @Transactional 方法再用 this 调用，事务不会生效
public int purgeBefore(long before) {
    int total = 0;
    int affected;
    do {
        Integer n = transactionTemplate.execute(status -> orderMapper.deleteBatchBefore(before, BATCH_SIZE));
        affected = n == null ? 0 : n;
        total += affected;
    } while (affected == BATCH_SIZE);
    return total;
}
```

- 批量 UPDATE 的条件要能排除已处理的行（如 `AND status = :old`），否则循环停不下来，中断后也无法续跑。
- 多个任务会并发处理同一批数据时，用 `FOR UPDATE SKIP LOCKED` 领取：PostgreSQL 直接加在子查询里；MySQL 8 在同一事务里先 `SELECT` 出 id 再更新或删除。
- MySQL 默认的 REPEATABLE READ 下，条件列没有索引时，UPDATE / DELETE 会锁住扫描到的所有行。先确认走索引。
- 多个事务更新同一组行时，按主键排序后再更新，避免死锁。
- 按时间清理的日志类大表，优先用分区表直接删分区。
- 逐行 `save()` 改批量：JPA 配 `hibernate.jdbc.batch_size`，但主键用 `IDENTITY` 时插入批处理不生效；MyBatis 用 `<foreach>` 多值插入或 `ExecutorType.BATCH`。

## 5. 流式读取

默认情况下 JDBC 驱动把整个结果集读进内存。只设 `fetchSize` 往往无效：

| 驱动 | 生效条件 |
|---|---|
| PostgreSQL | 必须关闭自动提交（即在事务里），并且 `fetchSize > 0`。实测 50 万行：自动提交下占用 125MB，事务内接近 0 |
| MySQL | `fetchSize = Integer.MIN_VALUE` 逐行读，或 URL 加 `useCursorFetch=true` 并设正数 `fetchSize` |

- MyBatis 用 `ResultHandler` 或 `Cursor<T>`；`Cursor` 必须在事务内消费完并关闭。JPA 用 `Stream<T>` + `try-with-resources`，并定期 `entityManager.clear()`，否则一级缓存仍会撑爆内存。
- GORM 用 `Rows()` 或 `FindInBatches`。后者按主键推进，不要再自定义排序。
- 流式读取期间一直占着连接，不要在循环里做慢的外部调用。处理慢就改成按主键分段查询：`WHERE id > :lastId ORDER BY id LIMIT 1000`。

## 6. 看 EXPLAIN

PostgreSQL 用 `EXPLAIN (ANALYZE, BUFFERS)`，MySQL 8.0.18+ 用 `EXPLAIN ANALYZE`。两者都会**真的执行**语句，写操作要包在 `BEGIN` / `ROLLBACK` 里。

| 看什么 | 有问题的信号 |
|---|---|
| 扫描方式 | 大表出现 `Seq Scan`（PG）或 `type = ALL`（MySQL） |
| 条件落在哪 | PG 里关键条件在 `Filter` 而不是 `Index Cond`；MySQL 的 `key_len` 只覆盖联合索引前几列 |
| 过滤浪费 | `Rows Removed by Filter` 远大于返回行数 |
| 估算偏差 | 估算行数和实际行数差 10 倍以上，先 `ANALYZE 表名` 更新统计信息 |
| 排序 | `Sort Method: external merge`（PG，落盘）；`Using filesort`、`Using temporary`（MySQL） |
| 循环次数 | 内层节点 `loops` 很大，实际耗时 = 单次耗时 × loops |

- 小表走全表扫描是正常的，返回大部分行时也是。不要为了消除 `Seq Scan` 加索引。
- 手写字面量看到的计划可能和线上不同。线上是绑定参数，参数类型不对时字面量测不出来。PostgreSQL 用 `PREPARE` 指定参数类型来复现。

## 7. 上线前用真实数据量验证

1. 造数据：行数取生产预估的 1~10 倍，并且要**倾斜**，例如一个大租户占一半。均匀数据测不出大租户的慢查询。

   ```sql
   -- PostgreSQL；MySQL 8 用递归 CTE 造数
   INSERT INTO orders (id, tenant_id, order_no, status, amount, create_time, deleted)
   SELECT g, CASE WHEN g % 2 = 0 THEN 1 ELSE g % 100 END, 'NO' || g, g % 4, g % 1000,
          1700000000000 + g * 1000, 0
   FROM generate_series(1, 1000000) g;
   ANALYZE orders;
   ```

2. 用最大的租户、最宽的筛选条件跑 `EXPLAIN ANALYZE`。
3. 数 SQL 条数：打开 ORM 的 SQL 日志，列表 1 行和 50 行各请求一次，条数应当相同。JPA 可在测试里开 `hibernate.generate_statistics`，断言语句数。
4. 加索引也要测：大表建索引会锁写。PostgreSQL 用 `CREATE INDEX CONCURRENTLY`（不能放在事务里，迁移工具要关掉该脚本的事务）；失败后会留下无效索引，要先删再重建。
