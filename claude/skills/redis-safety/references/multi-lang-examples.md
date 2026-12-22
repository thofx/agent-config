# Redis 安全：多语言示例

示例覆盖四件事：SCAN 分批删除、批量读取、分布式锁、限流计数。Lua 脚本含义见 `locks-and-consistency.md`。

## 一、Java：Spring Data Redis（StringRedisTemplate）

```java
private static final int DELETE_BATCH = 500;

private static final DefaultRedisScript<Long> UNLOCK = new DefaultRedisScript<>(
        "if redis.call('GET', KEYS[1]) == ARGV[1] then return redis.call('DEL', KEYS[1]) end return 0",
        Long.class);

private static final DefaultRedisScript<Long> COUNT_IN_WINDOW = new DefaultRedisScript<>(
        "local n = redis.call('INCR', KEYS[1]) "
                + "if n == 1 then redis.call('PEXPIRE', KEYS[1], ARGV[1]) end "
                + "return n",
        Long.class);

/** 按前缀删除。仅单机 / 哨兵可用，集群要逐个 master 扫描 */
public void deleteByPrefix(String prefix) {
    ScanOptions options = ScanOptions.scanOptions().match(prefix + "*").count(500).build();
    List<String> batch = new ArrayList<>(DELETE_BATCH);
    try (Cursor<String> cursor = redisTemplate.scan(options)) {
        while (cursor.hasNext()) {
            batch.add(cursor.next());
            if (batch.size() >= DELETE_BATCH) {
                redisTemplate.unlink(batch);
                batch.clear();
            }
        }
    }
    if (!batch.isEmpty()) {
        redisTemplate.unlink(batch);
    }
}

/** 拿到锁返回 token，没拿到返回 null */
public String tryLock(String key, Duration ttl) {
    String token = UUID.randomUUID().toString();
    Boolean ok = redisTemplate.opsForValue().setIfAbsent(key, token, ttl);
    return Boolean.TRUE.equals(ok) ? token : null;
}

public boolean unlock(String key, String token) {
    Long n = redisTemplate.execute(UNLOCK, Collections.singletonList(key), token);
    return n != null && n > 0;
}

public boolean allow(String key, int limit, Duration window) {
    Long n = redisTemplate.execute(COUNT_IN_WINDOW, Collections.singletonList(key),
            String.valueOf(window.toMillis()));
    return n != null && n <= limit;
}
```

- `RedisTemplate.scan(ScanOptions)` 需要 Spring Data Redis 2.7+。更早的版本用 `redisTemplate.execute((RedisCallback<...>) conn -> conn.scan(options))`，在回调内消费完游标。
- `setIfAbsent` 在 pipeline 或事务中返回 null，所以用 `Boolean.TRUE.equals` 判断。
- 前缀里有 `*`、`?`、`[` 时会被当作通配符，不要直接拼用户输入。

## 二、Java：Jedis

```java
ScanParams params = new ScanParams().match("user:*").count(100);
String cursor = ScanParams.SCAN_POINTER_START;
do {
    ScanResult<String> result = jedis.scan(cursor, params);
    handle(result.getResult());
    cursor = result.getCursor();
} while (!ScanParams.SCAN_POINTER_START.equals(cursor));
```

`Jedis` 实例不是线程安全的，从连接池取，用完关闭。

## 三、Go：go-redis v9

```go
var unlockScript = redis.NewScript(`
if redis.call('GET', KEYS[1]) == ARGV[1] then
    return redis.call('DEL', KEYS[1])
end
return 0`)

var countScript = redis.NewScript(`
local n = redis.call('INCR', KEYS[1])
if n == 1 then
    redis.call('PEXPIRE', KEYS[1], ARGV[1])
end
return n`)

func deleteByPrefix(ctx context.Context, rdb *redis.Client, prefix string) error {
	var cursor uint64
	for {
		keys, next, err := rdb.Scan(ctx, cursor, prefix+"*", 500).Result()
		if err != nil {
			return fmt.Errorf("scan: %w", err)
		}
		// 本页为空不代表结束
		if len(keys) > 0 {
			if err := rdb.Unlink(ctx, keys...).Err(); err != nil {
				return fmt.Errorf("unlink: %w", err)
			}
		}
		if next == 0 {
			return nil
		}
		cursor = next
	}
}

// getMany 批量读取，不存在的 key 不放进结果
func getMany(ctx context.Context, rdb *redis.Client, keys []string) (map[string]string, error) {
	pipe := rdb.Pipeline()
	cmds := make([]*redis.StringCmd, len(keys))
	for i, k := range keys {
		cmds[i] = pipe.Get(ctx, k)
	}
	// Exec 返回第一条失败命令的错误，key 不存在也算，所以要放过 redis.Nil 再逐条检查
	if _, err := pipe.Exec(ctx); err != nil && !errors.Is(err, redis.Nil) {
		return nil, fmt.Errorf("pipeline: %w", err)
	}
	result := make(map[string]string, len(keys))
	for i, cmd := range cmds {
		v, err := cmd.Result()
		if errors.Is(err, redis.Nil) {
			continue
		}
		if err != nil {
			return nil, fmt.Errorf("get %s: %w", keys[i], err)
		}
		result[keys[i]] = v
	}
	return result, nil
}

// tryLock 拿到锁返回 token；没拿到时 ok 为 false
func tryLock(ctx context.Context, rdb *redis.Client, key string, ttl time.Duration) (token string, ok bool, err error) {
	token = rand.Text()
	ok, err = rdb.SetNX(ctx, key, token, ttl).Result()
	return token, ok, err
}

func unlock(ctx context.Context, rdb *redis.Client, key, token string) error {
	return unlockScript.Run(ctx, rdb, []string{key}, token).Err()
}

func allow(ctx context.Context, rdb *redis.Client, key string, limit int64, window time.Duration) (bool, error) {
	n, err := countScript.Run(ctx, rdb, []string{key}, window.Milliseconds()).Int64()
	return n <= limit, err
}
```

- `rand.Text()` 来自 `crypto/rand`，需要 Go 1.24+；更早的版本用 `github.com/google/uuid`。
- 解锁不要用已经取消的请求 ctx，否则锁要等到 TTL 才释放。用 `context.WithoutCancel(ctx)` 再加超时。
- 集群用 `ClusterClient.ForEachMaster` 对每个 master 执行扫描；`Unlink` 多个 key 会跨槽，改用 pipeline 逐个删除。

## 四、Python：redis-py

```python
import uuid

UNLOCK = r.register_script("""
if redis.call('GET', KEYS[1]) == ARGV[1] then
    return redis.call('DEL', KEYS[1])
end
return 0
""")

def delete_by_prefix(prefix: str) -> None:
    batch: list[str] = []
    for key in r.scan_iter(match=f"{prefix}*", count=500):
        batch.append(key)
        if len(batch) >= 500:
            r.unlink(*batch)
            batch.clear()
    if batch:
        r.unlink(*batch)

def get_many(keys: list[str]) -> dict[str, str]:
    values = r.mget(keys) if keys else []
    return {k: v for k, v in zip(keys, values) if v is not None}

def try_lock(key: str, ttl_ms: int) -> str | None:
    token = uuid.uuid4().hex
    return token if r.set(key, token, nx=True, px=ttl_ms) else None

def unlock(key: str, token: str) -> bool:
    return UNLOCK(keys=[key], args=[token]) == 1
```

`redis.Redis` 默认返回 bytes，需要字符串时创建客户端加 `decode_responses=True`。`r.pipeline()` 默认带 `MULTI`，只想减少往返时传 `transaction=False`。

## 五、Node.js：ioredis

```typescript
import { randomUUID } from 'node:crypto';

const UNLOCK = `if redis.call('GET', KEYS[1]) == ARGV[1] then return redis.call('DEL', KEYS[1]) end return 0`;

async function deleteByPrefix(prefix: string): Promise<void> {
  for await (const keys of redis.scanStream({ match: `${prefix}*`, count: 500 })) {
    if (keys.length > 0) {
      await redis.unlink(...keys);
    }
  }
}

async function tryLock(key: string, ttlMs: number): Promise<string | null> {
  const token = randomUUID();
  const ok = await redis.set(key, token, 'PX', ttlMs, 'NX');
  return ok === 'OK' ? token : null;
}

async function unlock(key: string, token: string): Promise<boolean> {
  return (await redis.eval(UNLOCK, 1, key, token)) === 1;
}
```

`pipeline().exec()` 不会因为单条命令失败而 reject，返回 `[error, result]` 数组，要逐条检查 `error`。
