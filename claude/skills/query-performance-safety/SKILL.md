---
name: query-performance-safety
description: 防止 N+1、IN 列表过长、树遍历失控、重复查询、索引失效、深分页等查询性能陷阱。当代码涉及循环内查询、批量 ID 查询、递归/BFS、分页、count、批量更新删除、慢 SQL 与 EXPLAIN 时触发。
---

# 查询性能安全

项目自身规范优先于本技能；动手前先看项目用的 ORM、数据库版本和已有的批量查询写法。

租户条件见 multi-tenant-safety；大文件导出见 streaming-export-safety；接口超过 10 秒见 async-task-pattern。

**何时读 references**
- `references/multi-lang-examples.md`：Java（JPA、MyBatis）、Go、Python、Node 的完整写法，DTO 转换三种策略，树遍历完整代码。
- `references/sql-tuning.md`：写复杂 SQL、分页、批量更新删除、流式读取、看 EXPLAIN、上线前压数据时。

---

## 性能预算速查表

写完一个接口，数一遍它发出的 SQL 条数。数字是经验值，关键看是否随数据量增长。

| 查询模式 | 可接受的 SQL 数 | 警戒线 |
|---|---|---|
| 单实体查询 | 1~3 | 超过 5 |
| 列表查询 | 1 + 关联种类数（分页再加 1 次 count） | 与行数 N 相关就不可接受 |
| 树 / BFS | 层数 × 每层 IN 批次数，或 1 次递归 CTE | 与节点数线性相关 |
| 聚合统计 | 1 次，或 IN 分批数 | 把全量数据拉到内存再算 |

---

## 陷阱 1：循环内查询（N+1）

100 个元素就是 100 次往返。本地数据少看不出来，生产直接拖垮接口。HTTP / RPC 单条调用同理。

### 嗅探信号

- `for` / `stream` / `forEach` 里出现 `findById`、`selectById`、`getOne`、`getReferenceById`、`db.First`。
- 循环里调用 `convertToDTO`、`toXxxDTO`、`enrichXxx`、`fillXxx`、`buildXxx`。**这是最隐蔽的一种**：辅助方法内部藏着 4 次查询，6000 行列表就是 24000 条 SQL。
- 循环里调用别的 service 的 `getDetail()`。
- 响应时间随数据量线性增长，但单条 SQL 都不慢；SQL 总数 = 行数 × 常数。

框架自带的 N+1，代码里看不到循环：

| 位置 | 表现 | 处理 |
|---|---|---|
| JPA 懒加载关联 | 循环访问 `order.getUser().getName()`，或 Jackson 序列化时触发。Spring Boot 默认开启 `open-in-view`，会掩盖问题 | `JOIN FETCH` / `@EntityGraph`，或配置 `hibernate.default_batch_fetch_size` |
| JPA 集合 fetch + `Pageable` | Hibernate 把全部结果拉进内存再分页，只打一条警告日志 | 先分页查 id，再按 id 批量取关联 |
| MyBatis `<association select>` / `<collection select>` | 每行触发一次嵌套查询 | 改 JOIN 结果映射，或批量查后用 Map 组装 |
| MyBatis `<collection>` JOIN + 分页插件 | 一对多展开后，`LIMIT` 截的是明细行，主记录数不对 | 先分页查主表，再批量查明细 |
| GORM | 循环里 `db.First` | `Preload`，或显式 `IN` + map |

### 做法：先收集 ID，批量查一次，循环里只查 Map

```java
List<Long> userIds = orders.stream()
        .map(Order::getUserId)
        .filter(Objects::nonNull)
        .distinct()
        .collect(Collectors.toList());
Map<Long, User> userMap = userRepository.findByTenantIdAndIdIn(tenantId, userIds).stream()
        .collect(Collectors.toMap(User::getId, Function.identity()));
for (Order o : orders) {
    // 关联数据可能已被删除，必须处理 null
    User u = userMap.get(o.getUserId());
    o.setUserName(u == null ? "" : u.getName());
}
```

- 单条方法和批量方法成对提供：`findById` 配 `findByIdIn`，`findByFooId` 配 `findByFooIdIn`。缺批量方法时，上层只能写出 N+1。
- 列表用轻量 DTO，详情才用完整 DTO。先用 entity 筛选分组，只对最终要展示的行做转换。
- 按需取数：只有某个分支用得到的查询，放进那个分支，不要提到方法开头让所有路径都付代价。
- 别为了去掉 N+1 改成 `findAll()` 建 Map：表一大就把全表拉进内存。

---

## 陷阱 2：IN 列表过长或为空

### 各数据库的硬上限

| 数据库 | 上限 | 说明 |
|---|---|---|
| PostgreSQL | 每条语句 65535 个绑定参数 | 旧版 pgjdbc 只到 32767。实测 42.3.8（Spring Boot 2.7 的默认版本）超过后不仅报错，**连接也会被关闭**；42.5.1 支持到 65535 |
| MySQL | 服务端预编译 65535 个 | Connector/J 默认客户端拼接，受 `max_allowed_packet` 限制（5.7 默认 4MB，8.0 默认 64MB） |
| Oracle | 单个 IN 列表 1000 项（ORA-01795） | 新版本有放宽，以所用版本文档为准 |
| SQL Server | 2100 个参数 | |
| SQLite | 3.32.0 起 32766，更早 999 | |

到达硬上限之前就会变慢：解析和计划成本随参数数增长，不同长度的 IN 也是不同的语句文本，难以复用计划。MySQL 等值区间数达到 `eq_range_index_dive_limit`（默认 200）后改用统计信息估行数，可能选错索引。

### 做法

- 每批 **500**（经验值，低于上表所有上限），项目里只留一个常量。
- 上限按**参数总数**算：批量插入 500 行 × 20 列就是 10000 个参数。
- **分批前先去重**。同一个 ID 落在两批里，明细会重复，SUM 会多算。
- 只有 `SUM` / `COUNT` / `MAX` / `MIN` 能跨批合并。`AVG` 要分别累加 SUM 和 COUNT 再相除；`COUNT(DISTINCT)`、排序、`LIMIT` 分批后结果都不对，改用临时表或 JOIN。
- 仅 PostgreSQL：`WHERE id = ANY(?)` 传数组，只占一个参数。
- ID 本来就是从库里查出来的，优先改成 JOIN / 子查询，不要查出来再传回去。
- 对外批量接口用 `@Size(max = ...)` 限制入参长度。
- **空列表先返回**。`IN ()` 是语法错误；用 `<if test="ids != null and ids.size() > 0">` 包住条件更危险，空列表时条件消失，查询变全表，更新删除变成影响全部数据。

---

## 陷阱 3：树 / 图遍历没有边界

组织架构、邀请关系、文件夹、评论树。只限深度不够：第一层 1000 个，每个再带 100 个，第二层就是 10 万。

- 同时设 `MAX_DEPTH` 和 `MAX_TOTAL_NODES`（经验值 5000，按单节点大小调整）。
- 上限要写进**查询的 LIMIT**。查出 10 万行再在内存里截断，内存已经用掉了。
- 用 `visited` 集合判环，**根节点也要放进去**。脏数据里 A 的上级是 B、B 的上级是 A 很常见。写入时也要校验：不能把节点移动到自己的子孙下面。
- 每层的 ID 列表同样要按陷阱 2 分批。
- 截断时打 `log.warn`，并在返回值里带 `truncated` 标志。只截断不告知，调用方会把部分数据当成全部。
- 只要数量或合计时用聚合 SQL，不要拉全量再 `.size()`。节点数经常超过上限的 80% 时，改分页或按需展开。

递归 CTE 一次往返就够，但同样要有边界（写法见 `references/sql-tuning.md`）：PostgreSQL 遇到环会无限递归；MySQL 8 超过 `cte_max_recursion_depth`（默认 1000）直接报错。

---

## 陷阱 4：嵌套 service 重复查询

一个接口依次调 `countMembers()`、`sumPoints()`、`listMembers()`，每个内部都跑一遍同样的树遍历。单看都合理，合起来是 3 倍 SQL。

- **嗅探信号**：同一入口方法里对同一个底层查询调用多次；`countXxx` 和 `listXxx` 并存，且都跑完整查询。
- **做法**：把底层查询提为返回数据的公共方法，入口只调一次，把结果作为参数传给后续计算。被替代的旧方法标 `@Deprecated` 并尽快删除。
- 不要靠加缓存掩盖重复调用。

---

## 陷阱 5：查询没走索引

小表看不出差别。新增查询方法或 WHERE 条件时，对照现有索引检查：

| 失效原因 | 例子 | 处理 |
|---|---|---|
| 列上套函数或运算 | `LOWER(email) = ?`、`DATE(created_at) = ?` | 改成范围条件；确需函数时建表达式索引（PostgreSQL、MySQL 8.0.13+） |
| 参数类型与列不一致 | MySQL：varchar 列传数字，全表扫描。PostgreSQL：bigint 列传 `BigDecimal`，列被转成 numeric，全表扫描 | 参数类型与列一致 |
| 前导通配 | `LIKE '%abc'` | PostgreSQL 用 `pg_trgm`，或改全文检索 |
| 前缀匹配也失效 | 仅 PostgreSQL：非 C 排序规则下，`LIKE 'abc%'` 不走普通 B-tree | 建 `varchar_pattern_ops` 索引 |
| 跳过联合索引左侧列 | 索引 `(tenant_id, status, created_at)`，只按 `created_at` 查 | 等值列在前，范围和排序列在后 |

- JPA 的 `@Index` 只在 Hibernate 自动建表时生效，**不会给已有的表加索引**，必须写迁移脚本。
- 多租户表的联合索引把租户列放最左。已有 `(a, b)` 就不必再建 `(a)`。
- `deleted`、`status` 这类低区分度列不单独建索引。PostgreSQL 可用部分索引 `WHERE deleted = 0`。
- 结论以 `EXPLAIN` 为准，不靠猜。

---

## 陷阱 6：分页与 count

- **深分页**：`OFFSET 100000` 要先读出再丢弃 10 万行。改游标分页，用上一页最后一行的排序键做条件；必须支持跳页时限制最大页码。
- **排序必须唯一**：`ORDER BY created_at` 有并列值时，翻页会重复或漏行。末尾加主键。
- **count 常比查列表还慢**：无限滚动和「加载更多」不需要总数，多取一条判断有没有下一页。
- **多个 count 合并**：看板按状态统计时，用一条条件聚合代替 N 条 count。
- 判断是否存在用 `EXISTS` 或 `LIMIT 1`，不用 `count(*) > 0`。

---

## 陷阱 7：缓存用错

- key 里有高基数或不稳定的参数（`Pageable` 全部字段、当前时间、大对象的 `toString`），命中率接近零，还占内存。只缓存热门的前几页，key 显式列出全部有效参数。
- key 漏掉影响结果的参数（租户、语言、用户、排序），会返回别人的数据。
- 有 `@Cacheable` 却没有对应的 `@CacheEvict`；同类内部调用不经过代理，注解不生效。
- 要求强一致的数据不上缓存。

失效时机、TTL、击穿见 redis-safety。

---

## 检查清单

- [ ] 接口的 SQL 条数不随列表长度增长（用 1 行和 50 行数据各跑一次，比较条数）
- [ ] 循环里没有查询，也没有内部带查询的转换方法；关联缺失时有 null 处理
- [ ] 所有 IN 都去重、分批，空列表提前返回；更新删除在条件为空时不会放大到全表
- [ ] 树遍历有深度上限、写进 SQL 的节点上限、判环，截断有日志和标志
- [ ] 同一入口没有重复执行同一个重查询
- [ ] 新增条件有索引，索引写进迁移脚本，并用接近生产的数据量看过 `EXPLAIN`
- [ ] 分页有唯一排序，深分页有限制，count 确实需要才查
- [ ] 批量更新删除分批提交，每批一个事务
