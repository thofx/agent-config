# MyBatis（含 MyBatis-Plus、tk.mybatis、PageHelper）

目录：参数与动态 SQL / 条件丢失 / 更新与影响行数 / 批量写入 / 分页 / 结果映射 / 逻辑删除 / 多数据库兼容 / 其他

## 参数与动态 SQL

- 值用 `#{}`。`${}` 是文本拼接，只用于列名、表名、排序方向，且取值来自代码白名单：

```java
private static final Map<String, String> SORT_COLUMNS;

static {
    Map<String, String> columns = new HashMap<>();
    columns.put("createTime", "create_time");
    columns.put("amount", "total_amount");
    SORT_COLUMNS = Collections.unmodifiableMap(columns);
}

/**
 * 白名单之外的字段用默认排序；末尾补 id，保证翻页时顺序稳定
 */
static String orderBy(String field, String direction) {
    String column = SORT_COLUMNS.getOrDefault(field, "create_time");
    String dir = "asc".equalsIgnoreCase(direction) ? "ASC" : "DESC";
    return column + " " + dir + ", id " + dir;
}
```

- `<if test>` 里的 OGNL 有两个静默或难懂的坑：

| 写法 | 结果 |
|---|---|
| `<if test="status != null and status != ''">`，`status` 是 `Integer` 0 | OGNL 认为 `0 == ''`，条件**被丢掉**，查出全部状态。数字只判 `!= null` |
| `<if test="type == 'A'">` | 单字符被当成 `char`，抛 `NumberFormatException`。写成 `<if test='type == "A"'>` |

- 状态、类型的取值由 Java 枚举传入，XML 里不写 `status = 1` 这样的数字，否则枚举改值后 SQL 不会跟着变。
- `LIKE` 用 `CONCAT('%', #{kw}, '%')`，外面必须有非空判断。用户输入里的 `%`、`_` 会被当成通配符，需要精确匹配时先转义。

## 条件丢失

比报错更危险的是条件悄悄消失，范围变成全表。

| 场景 | 实际行为 | 做法 |
|---|---|---|
| 空集合的 `<foreach>` | 生成 `IN ()`，MySQL 和 PostgreSQL 都报语法错误 | Java 里提前返回 |
| 用 `<if test="ids.size() > 0">` 包住 `IN` | 条件消失，变成全表 | 不要这样修 |
| `<where>` 里全是 `<if>`，参数都为空 | 没有 `WHERE` | 更新、删除必须有一个不带 `<if>` 的条件 |
| tk.mybatis `Example.andEqualTo("id", null)` | 默认**静默跳过**这个条件 | 单条查询和更新前先判空 |
| MyBatis-Plus `wrapper.eq("id", null)` | 生成 `id = NULL`，查不到数据 | 可选条件用 `eq(id != null, "id", id)` |

```java
public List<Order> listByIds(Collection<Long> ids) {
    if (CollectionUtils.isEmpty(ids)) {
        return Collections.emptyList();
    }
    return orderMapper.selectByIds(ids);
}
```

空集合到底表示「不限制」还是「没有任何匹配」，必须在方法注释里写清。权限范围为空时要返回空结果，不能当成不限制。

## 更新与影响行数

- 更新、删除返回 `int` 并检查。0 行可能是不存在、不属于当前用户、状态已被别人改掉。
- MySQL Connector/J 默认返回**匹配行数**，新旧值相同也返回 1；连接串设了 `useAffectedRows=true` 时返回实际变更行数，相同值会得到 0。
- MySQL 的 `ON DUPLICATE KEY UPDATE`：新增返回 1，更新返回 2，不能用「等于 1」判断成功。
- selective 更新会跳过 `null`，无法清空字段。要清空时：先查出原记录再整行更新，或在 XML 里显式 `SET`；MyBatis-Plus 用 `LambdaUpdateWrapper.set(Order::getExpireTime, null)`。
- 状态流转带上原状态：`UPDATE ... SET status = #{to} WHERE id = #{id} AND status = #{from}`，0 行就是状态已变。

## 批量写入

- 一条 `INSERT ... VALUES (...), (...)` 是最快的常规写法，但要分批，每批 500 行左右（经验值）。硬上限：PostgreSQL 单条语句最多 65535 个绑定参数，即**行数 × 列数**；MySQL 受 `max_allowed_packet` 限制。列多或有大字段时减小批次。
- 通用的 `insertList` 会写全部列，`null` 也写进去，数据库默认值不生效，非空列直接报错。插入前补齐默认值。
- `ExecutorType.BATCH` 下单次调用返回固定值 `-2147482646`，不是影响行数；真实结果在 `flushStatements()` 里。要逐行判断是否成功时不要用它。
- MySQL 的 JDBC 批处理要在连接串加 `rewriteBatchedStatements=true`，否则仍是一条一条发。MyBatis-Plus 的 `saveBatch` 也依赖它。
- upsert 的 `UPDATE SET` 列清单是手写的，新增字段时最容易漏。

## 分页

PageHelper 把分页参数放在 `ThreadLocal` 里，由**下一条查询**消费：

```java
// 错误：分页作用到了 count 查询上，订单查的是全表
PageHelper.startPage(page, size);
int blocked = userMapper.countBlocked(userId);
List<Order> orders = orderMapper.listByUser(userId);

// 错误：参数先求值，里面的查询把分页用掉了
PageHelper.startPage(page, size);
List<Order> orders = orderMapper.list(buildCondition(deptMapper.listIds()));
```

- `startPage` 与目标查询之间不能有任何代码。如果没有执行查询就返回或抛异常，分页参数会留在线程里，影响下一个请求。用 `try (Page<Order> p = PageHelper.startPage(page, size)) { ... }` 可以保证清理。
- 查询结果实际是 `Page`，总数在它身上。`stream().map().collect()` 之后再 `new PageInfo<>(list)`，`total` 会变成当前页条数。先取总数，再转换。
- 一对多 `JOIN` 加 `<collection>` 时，分页按 JOIN 后的行数计算，主记录会变少。先分页查主表，再按 id 批量查子表。
- 排序字段有重复值时，两页之间会重复或遗漏。末尾加上 `id`。
- 页码很深时 `OFFSET` 仍要扫过前面所有行，改用 `WHERE id < #{lastId} ORDER BY id DESC LIMIT n`。

## 结果映射

- 有显式 `resultMap` 或列清单时，新增字段必须同步。漏掉时自定义 SQL 查出来是 `null`，通用方法却正常，很难发现。
- 返回类型写 `int`，而 `SUM` / `MAX` 没有数据返回 `NULL`，会抛 `BindingException`。用 `COALESCE(SUM(x), 0)` 或返回包装类型。
- 同一个 `SqlSession`（同一事务）里，相同语句和参数第二次返回的是**同一个 List 和对象**（一级缓存）。修改查询结果会影响后面的查询；在事务里循环查询等待别的线程改状态，永远等不到。查出来的对象不要就地修改，或在语句上设 `flushCache="true"`。
- `selectOne` 查到多行会抛 `TooManyResultsException`。不要用 `LIMIT 1` 掩盖，先确认唯一约束。

## 逻辑删除

- 手写 SQL 不会自动带 `deleted = 0`。`LEFT JOIN` 的条件要写在 `ON` 里，写进 `WHERE` 会变成内连接。
- 不要用「把 `deleted` 设为 1 再调通用更新」实现删除，框架可能忽略甚至改写这个字段，0 报错但没删掉。用框架的删除方法或手写 SQL。
- 通用方法里有些是**物理删除**（例如 tk.mybatis 的 `deleteByIds`）。第一次用时打开 SQL 日志确认。
- 框架的逻辑删除通常不更新 `update_time` / `update_by`。依赖删除时间的清理或同步任务要自己写进 SQL。
- 与唯一索引冲突：删除后不能再建同名记录。
  - PostgreSQL / SQLite：部分唯一索引 `CREATE UNIQUE INDEX uk_user_email ON app_user(email) WHERE deleted = 0`
  - MySQL：删除时把 `deleted` 设为该行 `id`，唯一索引建在 `(email, deleted)` 上，列类型要用 `BIGINT`
- 纯关联表（用户与角色）直接物理删除更简单。

## 多数据库兼容

只在项目确实要支持多种数据库时遵守；只用一种数据库的项目可以用它的特性。

| 写法 | PostgreSQL | MySQL 8 | 兼容写法 |
|---|---|---|---|
| `'a' \|\| 'b'` | 拼接 | 逻辑或，返回 0，**不报错** | `CONCAT(a, b)` |
| `CONCAT('%', NULL, '%')` | `%%`，匹配全部 | `NULL`，匹配不到 | 先判空 |
| `3 / 2` | `1` | `1.5` | `FLOOR(a / b)`；时间分桶用 `t - MOD(t, n)` |
| `x ^ 2` | 乘方 | 按位异或 | `POWER(x, 2)` |
| `CAST(x AS INTEGER)` | 支持 | 语法错误 | `CAST(x AS DECIMAL(10, 0))` |
| 字符串比较 | 区分大小写 | 默认不区分 | 两边 `LOWER()` |
| `ILIKE`、`::type` | 支持 | 不支持 | `LOWER() LIKE`、`CAST` |
| upsert | `ON CONFLICT ... DO UPDATE` | `ON DUPLICATE KEY UPDATE` | 分别写 |
| `NULL` 升序排序 | 在最后 | 在最前 | `ORDER BY CASE WHEN x IS NULL THEN 1 ELSE 0 END, x` |
| `UPDATE t SET a = a + 1, b = a` | `b` 得到旧值 | `b` 得到新值 | 不在同一条里引用被改的列 |
| 部分索引 | 支持 | 不支持 | 见「逻辑删除」 |

- `||` 和除法的差异不报错只出错结果，换库时优先全文搜索。
- 无法统一时，用 `databaseIdProvider` 加 `<select id="x" databaseId="mysql">`，不要在 Java 里拼不同的 SQL。
- H2 的兼容模式不能证明目标数据库可用，见 `testing.md`。

## 其他

- Mapper 接口多参数写 `@Param`，不要依赖编译参数。
- 删除 Mapper 接口时要一起删 XML，残留的 XML 会让启动失败。
- Flyway 默认替换脚本里的 `${...}`，**注释里的也会替换**，未定义时启动失败。脚本和注释里都不要写这种形式。
