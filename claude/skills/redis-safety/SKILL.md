---
name: redis-safety
description: 防止 Redis 阻塞、内存泄漏、锁失效和缓存不一致。当操作 Redis（RedisTemplate、Redisson、Jedis、go-redis、redis-py、ioredis）或写缓存、分布式锁、限流、计数、SCAN、Pipeline、Lua 时触发。
---

# Redis 安全

项目自身规范优先于本技能；动手前先看项目用的客户端、Redis 版本、部署方式（单机 / 哨兵 / 集群）和已有的 key 命名。

**何时读 references**
- `references/locks-and-consistency.md`：写分布式锁、限流、缓存失效、缓存与数据库一致性时。
- `references/multi-lang-examples.md`：需要 SCAN、Pipeline、锁、限流的 Java / Go / Python / Node 完整代码时。

---

## 禁止操作

| 禁止 | 替代 | 原因 |
|---|---|---|
| `KEYS pattern` | `SCAN` 游标迭代 | O(N) 且单线程执行，期间所有请求停摆。权限变更清缓存这类常态操作里最容易混进来 |
| `FLUSHDB` / `FLUSHALL` | 按前缀 `SCAN` + 分批 `UNLINK` | 实例常被多个应用共用，锁、会话、队列会一起丢 |
| 缓存、锁、计数器不带 TTL | 写入时一并设 TTL | 内存只增不减；锁没有 TTL，进程崩溃后永远不释放 |
| 对大集合用 `HGETALL`、`SMEMBERS`、`LRANGE 0 -1` | `HSCAN` / `SSCAN` / 分段读 | 与 `KEYS` 一样阻塞 |
| `DEL` 大 key | `UNLINK`（Redis 4+） | `DEL` 同步释放内存，会卡住主线程 |
| 生产环境长时间开 `MONITOR` | `SLOWLOG`、抽样 | 明显拖低吞吐 |

确实要长期保存的数据（配置、累计计数）可以不设 TTL，但要写明原因、谁负责清理，并确认实例的淘汰策略不会把它删掉。

---

## 1. SCAN 的语义

- `COUNT` 是每次**检查**多少个槽位的提示，不是返回条数。返回空列表不代表结束，**只有游标回到 0 才结束**。
- `MATCH` 在取出之后才过滤。在 1 亿个 key 里找 10 个，也要扫完 1 亿个。需要频繁按组清理时，用一个 Set 记录成员，或用第 5 节的版本号失效。
- **同一个 key 可能返回多次**，处理逻辑必须幂等，计数前先去重。迭代期间新增或删除的 key 不保证出现。
- 删除时每 500 个一批 `UNLINK`（经验值）。逐个删是 N 次往返，一次删几万个又成了阻塞命令。
- 集群下 `SCAN` 只扫当前节点，要遍历所有 master。Spring Data Redis 在集群连接上直接 `scan(options)` 会抛异常，go-redis 用 `ForEachMaster`。
- Spring 的 `Cursor` 用完要关闭（`try-with-resources`），否则泄漏连接。

## 2. TTL

- **写入和设 TTL 必须是一条命令**：`SET key value EX 60`。先 `SET` 再 `EXPIRE`，中间崩溃就留下永久 key。
- **普通 `SET` 会清掉原有 TTL**。更新值又想保留过期时间，用 `KEEPTTL`（Redis 6+）或重新带上 `EX`。`INCR`、`HSET` 不影响 TTL。
- `EXPIRE key 0` 或负数会立即删除 key。TTL 由「到期时间减当前时间」算出时，下限取 1 秒。
- 同一批写入的缓存加随机抖动，避免同时过期：`base + random(0, base / 10)`（经验值）。
- go-redis 的 `Set(ctx, k, v, 0)` 表示不过期，不是立即过期。
- Spring `RedisCacheManager` 默认 TTL 是永久，要显式配置 `entryTtl`。

## 3. 大 key 与热 key

阈值是经验值，按延迟要求调整：

- String 的 value 不超过 10KB；集合类元素不超过 5000 个。超过就按业务维度或哈希分片拆 key。
- 只增不减的 Set / ZSet（在线用户、会话列表）要有清理逻辑：ZSet 用时间做 score，写入时顺手 `ZREMRANGEBYSCORE`。
- 排查大 key：`redis-cli --bigkeys`、`MEMORY USAGE key`。
- 热 key 会打满单个分片，加节点没用。处理：进程内短 TTL 缓存（几秒），或把 key 复制成 `key:{0..n}` 多份随机读。

## 4. Pipeline、事务、Lua 怎么选

| | 减少往返 | 执行期间不被插队 | 能根据中间结果做判断 | 出错回滚 |
|---|---|---|---|---|
| Pipeline | 是 | 否 | 否 | 否 |
| `MULTI` / `EXEC` | 配合 pipeline | 是 | 否（要配 `WATCH`） | **否** |
| Lua | 是 | 是 | 是 | **否** |

- 事务和 Lua 都不回滚：中间某条报错，之前的写入仍然生效。先校验，后写入。
- 循环里单次 `GET` / `SET` 改 Pipeline 或 `MGET`，每批几百到一千条（经验值），过大会撑高两端缓冲区。
- **要逐条检查 Pipeline 结果**。go-redis 的 `Exec` 返回第一条失败命令的错误，某个 key 不存在时就是 `redis.Nil`，不能据此判定整批失败。
- Spring 的 `executePipelined` 回调内，所有命令都返回 null，结果在方法返回的列表里，回调本身必须返回 null。
- Lua 执行期间整个实例阻塞，脚本里不要遍历大集合。所有 key 都通过 `KEYS` 传入，不要在脚本里拼。

## 5. 缓存问题对照

| 问题 | 表现 | 做法 |
|---|---|---|
| 穿透 | 查不存在的数据，每次都打到库 | 空结果也缓存，TTL 短（如 60 秒）；先校验参数格式 |
| 击穿 | 热点 key 过期瞬间，大量请求同时回源 | 互斥回源，或逻辑过期后异步刷新。Spring `@Cacheable(sync = true)` 只在单个 JVM 内互斥 |
| 雪崩 | 大批 key 同时过期，或 Redis 宕机 | TTL 抖动；回源限流；Redis 异常时要有明确的降级策略 |
| 脏数据 | 改了库，缓存仍是旧值 | **先提交事务，再删缓存**；TTL 兜底 |

- 事务内删缓存是最常见的错误：删除后、提交前，别的请求读到旧值又写回缓存，之后一直是旧的。
- 更新时**删**缓存，不要写新值。并发更新时后写的可能是旧数据。
- 成组失效用版本号：key 里带 `gen`，失效时 `INCR gen`，旧 key 等 TTL 自然过期，不需要 `SCAN`。
- 反序列化失败按未命中处理：删掉该 key，回源，记一条警告日志。不能让一条坏缓存把接口打挂。

## 6. 分布式锁要点

1. 加锁：`SET key token NX PX ttl`，token 用 UUID。`System.nanoTime()`、线程 ID 在多机间会重复。
2. 释放用 Lua 比较 token 再删。先 `GET` 再 `DEL` 不是原子操作，会删掉别人的锁。
3. 业务耗时可能超过 TTL 时必须续期。Redisson 看门狗**只在不传 `leaseTime` 时生效**。
4. **锁要包住事务**：先加锁，再开事务，提交后再解锁。在 `@Transactional` 方法内加解锁，解锁时事务还没提交。
5. 锁不保证绝对互斥（主从切换、长时间 GC 都会破坏）。金额、库存最终靠数据库唯一约束、版本号或条件更新兜底。
6. 没抢到锁要有明确处理：返回「处理中」、有限次重试或跳过，不能当作成功继续执行。

## 7. 序列化与 key 命名

- key 格式 `应用:模块:用途:标识`。多租户系统的 key 必须含租户标识，漏掉就是跨租户泄露，见 multi-tenant-safety。匿名和登录用户的结果也要分开。
- `RedisTemplate` 默认用 JDK 序列化：key 在命令行里不可读，类一改就反序列化失败，`INCR` 也会报错。用 `StringRedisTemplate` + JSON。
- 用不同序列化器的两个 Template 读写同一个 key，会读不到或报错。Lua 的 `ARGV` 也经过序列化，锁脚本用 `StringRedisTemplate` 执行。
- JSON 里写入 Java 类名（`GenericJackson2JsonRedisSerializer`）时，类改名或移动包后旧缓存读不出来；内容可被外部写入时还有反序列化漏洞风险。
- 滚动发布时新旧版本同时读写缓存：只加字段，并忽略未知字段；不兼容的改动换 key 版本（`order:v2:`）。

## 8. 集群模式

- 多 key 命令、事务、Lua 涉及的 key 必须在同一个槽，否则报 `CROSSSLOT`。用 hash tag：`order:{1001}:lock` 和 `order:{1001}:stock` 只按 `1001` 计算槽位。
- hash tag 不要用租户 ID 这类粗粒度的值，大租户的数据会全部落在一个节点。
- 单机环境测不出这些问题。代码可能部署到集群时，用 `--cluster-enabled yes` 起一个节点跑一遍。

---

## 检查清单

- [ ] 没有 `KEYS`、`FLUSH*`；`SCAN` 以游标为 0 判断结束，处理逻辑幂等，删除分批
- [ ] 每个 key 都有 TTL，或写明了不过期的理由；值和 TTL 一次写入
- [ ] 计数器的 `INCR` 与 `EXPIRE` 是原子的
- [ ] 集合类型有元素上限或清理逻辑
- [ ] 循环里的单次命令已改为批量，且逐条检查了结果
- [ ] 锁有唯一 token、原子释放、续期或足够的 TTL，且在事务外层；有数据库约束兜底
- [ ] 缓存在事务提交后删除；空结果有短 TTL 缓存；坏数据按未命中处理
- [ ] key 包含租户及所有影响结果的参数
- [ ] 明确了 Redis 不可用时的行为：缓存类降级回源，锁和限流类要选定放行还是拒绝
