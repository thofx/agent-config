# 分布式锁、限流与缓存一致性

Lua 脚本在 Redis 7 上验证过。各语言的完整代码见 `multi-lang-examples.md`。

## 1. 分布式锁

### 脚本

```lua
-- 释放：值相同才删除
if redis.call('GET', KEYS[1]) == ARGV[1] then
    return redis.call('DEL', KEYS[1])
end
return 0
```

```lua
-- 续期：值相同才延长
if redis.call('GET', KEYS[1]) == ARGV[1] then
    return redis.call('PEXPIRE', KEYS[1], ARGV[2])
end
return 0
```

续期返回 0 说明锁已经丢了，应当中止业务，而不是继续执行。

### Redisson

| 写法 | 看门狗 |
|---|---|
| `lock.lock()` | 生效 |
| `lock.tryLock(3, TimeUnit.SECONDS)`：只有等待时间 | 生效 |
| `lock.lock(30, TimeUnit.SECONDS)` | 不生效，30 秒后自动释放 |
| `lock.tryLock(3, 30, TimeUnit.SECONDS)` | 不生效，30 秒后自动释放 |

- 看门狗默认把锁设为 30 秒（`lockWatchdogTimeout`），每隔三分之一时间续期一次。进程崩溃后，最多 30 秒锁自动释放。
- 只有加锁的线程能解锁，否则抛 `IllegalMonitorStateException`。异步回调里解锁会踩到。
- 任务卡死时，看门狗会一直续期，锁永远不释放。锁内的外部调用必须有超时。

```java
RLock lock = redissonClient.getLock("app:order:pay:" + orderId);
if (!lock.tryLock(3, TimeUnit.SECONDS)) {
    throw new BusinessException("订单正在处理，请稍后重试");
}
try {
    // 事务方法在另一个 Bean 里：返回时事务已经提交，再解锁才安全
    orderTxService.pay(orderId);
} finally {
    if (lock.isHeldByCurrentThread()) {
        lock.unlock();
    }
}
```

### 先想想能不能不用锁

- 防重复提交、防重复创建：数据库唯一索引。
- 扣库存、改状态：条件更新 `UPDATE ... SET stock = stock - :n WHERE id = :id AND stock >= :n`，检查影响行数。
- 定时任务防并发：调度平台的阻塞策略，或 `FOR UPDATE SKIP LOCKED`。

## 2. 计数与限流

`INCR` 和 `EXPIRE` 分两次发送时，中间崩溃会留下没有 TTL 的计数器，用户被永久限流。

```lua
-- 固定窗口：首次计数时设过期，返回当前计数
local n = redis.call('INCR', KEYS[1])
if n == 1 then
    redis.call('PEXPIRE', KEYS[1], ARGV[1])
end
return n
```

- 不要每次都 `EXPIRE`：窗口会不断顺延，持续有请求时计数永远不清零。除非业务就是要「最后一次失败后再锁 15 分钟」。
- Redis 7+ 可用 `EXPIRE key ttl NX`，放进 `MULTI`，不写 Lua。
- 固定窗口在边界处最多放过 2 倍流量。要求严格时用滑动窗口（ZSet）或令牌桶；Redisson 有 `RRateLimiter`。
- 登录、验证码这类防爆破场景，**先计数再校验**。先校验再计数，并发请求能绕过次数限制。校验通过后把计数退还或清掉；退还前先判断 key 存在，否则 `DECR` 会造出一个没有 TTL 的 key。

## 3. 缓存与数据库一致性

### 提交后再删

```java
@Transactional(rollbackFor = Exception.class)
public void updateProduct(Product product) {
    productMapper.update(product);
    eventPublisher.publishEvent(new ProductChangedEvent(product.getTenantId(), product.getId()));
}

@TransactionalEventListener(phase = TransactionPhase.AFTER_COMMIT, fallbackExecution = true)
public void onProductChanged(ProductChangedEvent event) {
    stringRedisTemplate.delete(productKey(event.getTenantId(), event.getId()));
}
```

- **没有事务时，`@TransactionalEventListener` 默认不执行**，缓存不会被清。`fallbackExecution = true` 让它在无事务时立即执行。
- `AFTER_COMMIT` 回调里再写数据库，需要新开事务（`REQUIRES_NEW`），否则不会提交。
- 删除失败时数据库已经提交，无法回滚。要靠 TTL 兜底；要求更高时用消息重试或订阅 binlog 删除。

### 仍然存在的窗口

请求 A 未命中，从库里读到旧值；请求 B 更新并删缓存；A 再把旧值写进缓存。概率低，但会一直脏到 TTL 到期。

- 大多数业务：设合理的 TTL，接受这个窗口。
- 使用读写分离时窗口会变大：回源可能读到还没同步的从库。更新后的短时间内回源读主库，或延迟几百毫秒再删一次。
- 要求更严：用版本号。**先读 `gen`，再查库，按刚才读到的 `gen` 拼 key 写入**。期间发生过更新，旧数据就写在没人再读的 key 上。

### 版本号失效的注意点

- `gen` 这个 key 不能设 TTL，也不能被淘汰。它丢失后从 0 重新开始，会读到以前的旧缓存。可以用时间戳做初始值来避免。
- 旧版本的数据只能等 TTL 清理，所以数据 key 必须有 TTL，且不宜太长。

## 4. 实例配置要确认的

- `maxmemory-policy`：`allkeys-*` 会淘汰没设 TTL 的数据，`noeviction` 会在内存满时让写入报错。缓存和锁、队列、会话混用一个实例时，淘汰策略没法同时满足两边，应当分开部署。
- 主从复制是异步的，主库宕机切换时，刚写入的锁和计数可能丢失。
- 客户端必须设连接超时和命令超时。默认值可能长达数十秒，Redis 一慢就会拖垮应用线程池。
