# 并发写与数据一致性

目录：获取或创建 / 防重复提交与结算 / 原子更新 / 乐观锁 / 避免死锁 / 条件聚合 / Redis 与 DB

## 获取或创建

「先查，没有就插」在并发下会插出重复数据，或抛唯一冲突。必须有**唯一索引**，再处理冲突。

直接在原事务里 catch 冲突再查一次，是最常见的错误写法：

| 环境 | 冲突之后会怎样 |
|---|---|
| PostgreSQL | 整个事务已中止，后续任何 SQL 都报 `current transaction is aborted` |
| JPA（任意数据库） | 事务已标记只能回滚，提交时抛 `UnexpectedRollbackException` |
| MySQL（默认 `REPEATABLE READ`） | 可以继续，但普通查询用的是旧快照，**查不到**别人刚插入的行 |

**方案一：独立事务插入（通用）**

```java
@Service
public class AccountManager {

    private final AccountRepository accountRepository;
    private final TransactionTemplate newTx;

    public AccountManager(AccountRepository accountRepository, PlatformTransactionManager txManager) {
        this.accountRepository = accountRepository;
        this.newTx = new TransactionTemplate(txManager);
        this.newTx.setPropagationBehavior(TransactionDefinition.PROPAGATION_REQUIRES_NEW);
    }

    /**
     * 返回账户 id。唯一索引：account(user_id)
     */
    public Long getOrCreateId(Long userId) {
        return accountRepository.findByUserId(userId)
                .map(Account::getId)
                .orElseGet(() -> createOrLoad(userId));
    }

    private Long createOrLoad(Long userId) {
        try {
            // saveAndFlush 让冲突在这里抛出，而不是等到提交
            return newTx.execute(status -> accountRepository.saveAndFlush(new Account(userId)).getId());
        } catch (DataIntegrityViolationException e) {
            // 重新查询也用新事务，避开外层事务的旧快照
            return newTx.execute(status -> accountRepository.findByUserId(userId)
                    .map(Account::getId)
                    .orElseThrow(() -> new IllegalStateException("账户创建冲突后仍查不到", e)));
        }
    }
}
```

- 新建的行不随外层事务回滚，只适合「空账户」「默认配置」这类留着也无害的数据。
- 独立事务会多占一个连接，见 `spring.md`。没有外层事务时不存在这个问题。
- 返回 id 而不是实体：在新事务里加载的实体，对外层来说是游离状态。
- `DataIntegrityViolationException` 也包括非空、外键错误。冲突后查不到要抛出，不能忽略。MyBatis 下可以捕获更精确的 `DuplicateKeyException`。

**方案二：数据库原生语句（MyBatis 首选）**

```sql
-- PostgreSQL / SQLite：冲突时影响 0 行，事务仍可继续
INSERT INTO account (user_id, balance) VALUES (#{userId}, 0) ON CONFLICT (user_id) DO NOTHING;

-- MySQL：不要用 INSERT IGNORE，它会把数据截断等错误也一起忽略
INSERT INTO account (user_id, balance) VALUES (#{userId}, 0) ON DUPLICATE KEY UPDATE user_id = user_id;
```

然后再查询。MySQL 在 `REPEATABLE READ` 事务里要用 `SELECT ... FOR UPDATE` 读到最新行。

## 防重复提交与结算

```java
// 错误：两个请求同时通过检查，重复结算
if (!rewardRepository.existsByPeriod(period)) {
    rewardRepository.save(new Reward(period));
}
```

- 用业务唯一键建唯一索引，例如 `(customer_id, reward_type, period)`。冲突说明已处理过，记日志并按成功返回。
- 冲突处理同样要注意上一节的事务问题：把「插入并处理」放在一个独立方法里开事务，在**事务外**捕获冲突。
- 定时任务多实例执行时，用条件更新认领：`UPDATE task SET status = 'RUNNING', owner = ? WHERE id = ? AND status = 'PENDING'`，影响 1 行才执行。失败重试的任务要把重试次数也放进条件，避免两个实例先后发送。

## 原子更新

```java
// 错误：两个线程都读到 100，各扣 30，最后剩 70
Account account = accountRepository.findById(id).orElseThrow(NotFoundException::new);
account.setBalance(account.getBalance().subtract(amount));
accountRepository.save(account);
```

把计算和条件交给数据库，用影响行数判断结果：

```java
@Modifying(flushAutomatically = true, clearAutomatically = true)
@Query("UPDATE Account a SET a.balance = a.balance - :amount WHERE a.id = :id AND a.balance >= :amount")
int deduct(@Param("id") Long id, @Param("amount") BigDecimal amount);
```

```xml
<update id="deduct">
    UPDATE account SET balance = balance - #{amount}
    WHERE id = #{id} AND balance &gt;= #{amount}
</update>
```

```java
@Transactional(rollbackFor = Exception.class)
public void pay(Long accountId, BigDecimal amount) {
    if (amount == null || amount.signum() <= 0) {
        throw new BusinessException("金额必须大于 0");
    }
    if (accountMapper.deduct(accountId, amount) == 0) {
        throw new BusinessException("余额不足或账户不存在");
    }
    ledgerMapper.insert(accountId, amount.negate());
}
```

- 必须校验金额为正，否则负数会变成充值。
- 同时写一条流水，并给业务单号建唯一索引，防止重试时重复扣减。

## 乐观锁

计算复杂、一条 SQL 写不出来时用 `@Version` 或手写 `WHERE version = #{version}`。

- 重试必须在**事务外**，每次重新读取并开新事务。在同一事务里重试，MySQL 会一直读到同一个旧快照。
- 限制重试次数（经验值 3 次），用尽后报错让用户重试。
- 冲突频繁时改用条件更新或 `SELECT ... FOR UPDATE`。

## 避免死锁

- 一个事务要更新多行时，先按 id 排序，所有地方保持同样的顺序。
- 多张表的更新顺序也要一致。
- 死锁发生后数据库会回滚其中一个事务，捕获 `PessimisticLockingFailureException` 后在事务外整体重试。

## 条件聚合

同一张表上要多个条件计数时，一条 `CASE WHEN` 代替多条 `COUNT`：

```sql
SELECT COUNT(*) AS total_count,
       COALESCE(SUM(CASE WHEN status = #{paid} THEN 1 ELSE 0 END), 0) AS paid_count,
       COALESCE(SUM(CASE WHEN status <> #{paid} AND due_date < #{today} THEN 1 ELSE 0 END), 0) AS overdue_count
FROM orders
WHERE customer_id = #{customerId}
```

没有数据时 `SUM` 返回 `NULL`，要加 `COALESCE`。JPA 写法见 `jpa.md`。

## Redis 与 DB

Redis 不参与 `@Transactional`，DB 回滚时 Redis 不会恢复。先确定谁是准：

| Redis 的角色 | 顺序 | 失败后 |
|---|---|---|
| 缓存（多数情况） | 写 DB → **提交后**删缓存 | 靠 TTL 兜底，删除失败记日志 |
| 高并发扣减的前置 | Redis 原子扣减 → 写 DB | 事务回滚时回补，定期对账 |

**作为缓存：**

- 删除缓存，而不是更新。两个线程并发更新时，后写 DB 的可能先写缓存，留下旧值。
- 必须在提交后删。提交前删，另一个请求会读到旧数据并重新写进缓存，一直到过期。用 `spring.md` 的 `AfterCommit`。

**作为扣减前置：**

- 校验和扣减在同一个数据源完成。不要用 DB 的库存做判断，再去扣 Redis：两边数值不一致，判断没有意义。
- 只信原子操作的结果。`DECRBY` 对不存在的 key 会从 0 开始减，得到负数，看起来像库存不足，实际是没预热。用 Lua 一次完成「存在、足够、扣减」，脚本写法见 redis-safety。
- 数量先校验为正，负数会变成加库存。

```java
@Transactional(rollbackFor = Exception.class)
public void lockStock(Long productId, int quantity) {
    // 返回 1 成功，0 库存不足，-1 未预热
    long result = stockCache.tryDeduct(productId, quantity);
    if (result != 1) {
        throw new BusinessException(result == 0 ? "库存不足" : "库存未初始化");
    }
    TransactionSynchronizationManager.registerSynchronization(new TransactionSynchronization() {
        @Override
        public void afterCompletion(int status) {
            if (status == STATUS_ROLLED_BACK) {
                stockCache.giveBack(productId, quantity);
            }
        }
    });
    stockLockMapper.insert(productId, quantity);
}
```

- 不要用方法内的 `try-catch` 回补：提交阶段才失败、或外层事务回滚时，catch 执行不到，Redis 少掉的库存就丢了。
- 扣减后进程宕机，回补也不会执行，所以必须有对账任务，以 DB 为准修正。
- 最终仍在 DB 用条件更新兜底，防止超卖。

选择：

```
Redis 和 DB 都要写？
├─ Redis 只是缓存 → 写 DB，提交后删缓存
├─ 并发不高（单行每秒几十次以内，经验值）→ 只用 DB 条件更新，不引入 Redis 扣减
└─ 热点扣减 → Redis 前置 + 回滚回补 + 对账
```
