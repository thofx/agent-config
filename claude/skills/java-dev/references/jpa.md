# JPA / Spring Data JPA

## @Modifying

```java
@Modifying(flushAutomatically = true, clearAutomatically = true)
@Query("UPDATE Product p SET p.categoryId = :newId WHERE p.categoryId = :oldId")
int reparent(@Param("oldId") Long oldId, @Param("newId") Long newId);
```

- **必须在事务里调用**，否则抛 `InvalidDataAccessApiUsageException: Executing an update/delete query`。最常见的原因是自调用让 `@Transactional` 失效，见 `spring.md`。
- `deleteByXxx` 这类派生删除同样要求事务。它先查再逐条删，数据多时改用 `@Modifying` 批量删除。
- 批量更新直接改数据库，已加载的实体仍是旧值。`clearAutomatically = true` 会清空持久化上下文，让后续查询重新加载。
- 只写 `clearAutomatically` 会**丢掉其他实体尚未刷新的修改**，所以要同时写 `flushAutomatically = true`。
- 批量更新不会增加 `@Version`，也不触发 `@PreUpdate` 和审计字段填充，需要时自己写进语句。

## 保存与脏检查

- 事务里查出的实体，改了字段就会在提交时更新，**不调 `save` 也会**。不想落库的临时修改要在 DTO 上做。
- 手动赋值 id 的实体，`save()` 会先 `SELECT` 再决定插入还是更新。实现 `Persistable` 或加 `@Version`（包装类型）可以避免。
- `save()` 不一定立即执行 SQL：非自增主键时，唯一冲突等异常在**提交时**才抛，方法里的 `try-catch` 捕获不到。需要当场知道结果时用 `saveAndFlush()`。
- 捕获到冲突也不能在原事务里继续：事务已标记为只能回滚。正确写法见 `concurrency-db-patterns.md`。
- `saveAll()` 默认仍是逐条插入。设置 `hibernate.jdbc.batch_size` 才会批量，而 `GenerationType.IDENTITY` 会让插入批处理失效。大量导入用 `JdbcTemplate.batchUpdate`。
- 生产环境 `ddl-auto` 只用 `validate` 或 `none`，表结构变更走 Flyway / Liquibase。

## 抓取

```java
@Query("SELECT DISTINCT u FROM User u LEFT JOIN FETCH u.orders WHERE u.id IN :ids")
List<User> findWithOrders(@Param("ids") Collection<Long> ids);

@EntityGraph(attributePaths = "orders")
List<User> findByStatus(UserStatus status);
```

- 关联默认设成 `LAZY`。`@ManyToOne` / `@OneToOne` 默认是 `EAGER`，要显式改。
- Hibernate 5 的 `JOIN FETCH` 会返回重复的主实体，需要 `DISTINCT`；Hibernate 6 自动去重。
- **集合的 `JOIN FETCH` 不能与分页一起用**：Hibernate 会把全部数据查到内存再分页，只打一条警告日志。先分页查 id，再按 id 抓取。
- 同时抓取两个 `List` 会抛 `MultipleBagFetchException`；改成 `Set` 不报错，但会产生笛卡尔积。
- `LazyInitializationException` 表示在事务外访问懒加载字段。在 Service 里转成 DTO，不要靠 `spring.jpa.open-in-view=true`（它会让连接占用到响应结束，而且是默认值，建议显式关闭）。

循环查询的改法见 query-performance-safety。

## Entity

- 不用 `@Data`。`toString` 会触发懒加载，双向关联时无限递归；基于全部字段的 `hashCode` 在保存后发生变化，对象在 `HashSet` 里就找不到了。用 `@Getter` / `@Setter`，按 id 实现判等：

```java
@Override
public boolean equals(Object o) {
    if (this == o) {
        return true;
    }
    if (o == null || Hibernate.getClass(this) != Hibernate.getClass(o)) {
        return false;
    }
    return id != null && id.equals(((Order) o).getId());
}

@Override
public int hashCode() {
    return Hibernate.getClass(this).hashCode();
}
```

- 枚举字段写 `@Enumerated(EnumType.STRING)` 或自定义转换器。默认按序号存，枚举中间插入一项后历史数据全部错位。
- 需要无参构造器；`record` 和 `final` 类不能做 Entity。

## 聚合到 DTO

```java
@Query("SELECT new com.example.order.OrderStats(" +
       "COUNT(o), " +
       "COALESCE(SUM(CASE WHEN o.status = :paid THEN 1 ELSE 0 END), 0)) " +
       "FROM Order o WHERE o.customerId = :customerId")
OrderStats stats(@Param("customerId") Long customerId, @Param("paid") OrderStatus paid);
```

`COUNT` 和整数的 `SUM` 都返回 `Long`，构造器参数类型要对应。没有匹配行时 `SUM` 是 `NULL`，参数声明成 `long` 会失败，所以要 `COALESCE`。

## Native SQL

**别名避开保留字。** `@Query(nativeQuery = true)` 的列别名是保留字时会报语法错误：

```java
// 错误：year_month 是 MySQL 保留字
@Query(value = "SELECT DATE_FORMAT(o.order_date, '%Y-%m') AS year_month, COUNT(*) AS cnt " +
               "FROM orders o GROUP BY year_month", nativeQuery = true)

// 正确
@Query(value = "SELECT DATE_FORMAT(o.order_date, '%Y-%m') AS ym, COUNT(*) AS cnt " +
               "FROM orders o GROUP BY ym", nativeQuery = true)
```

| 数据库 | 用作列名或别名的情况 |
|---|---|
| MySQL 8 会报错 | `year_month`、`order`、`group`、`key`、`range`、`column`、`rank`、`rows`、`groups`、`system`、`lead`、`lag`、`window` |
| MySQL 8 可用但不建议 | `status`、`name`、`type`、`value`、`date`、`time`、`user`、`role` |
| PostgreSQL | `AS` 后面几乎都能用，但作为**列名**时 `user`、`order`、`group`、`table` 必须加引号 |

`rank`、`rows`、`groups`、`system`、`lead`、`lag`、`window` 是 MySQL 8.0 新增的保留字，5.7 能跑的 SQL 升级后会失败。用 `ym`、`cnt`、`sort_no` 这类不会冲突的名字；必须用时 MySQL 加反引号，PostgreSQL 加双引号。

- PostgreSQL 的 `::type` 里有冒号，Hibernate 5 会当成参数解析而报错。用 `CAST(x AS type)`。
- 分页的 Native 查询要自己写 `countQuery`，复杂 SQL 自动推导的计数语句经常出错。
