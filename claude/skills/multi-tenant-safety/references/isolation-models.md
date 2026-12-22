# 隔离模型、过滤机制与隔离测试

## 一、三种隔离模型

| | 共享表 + 租户字段 | 每租户一个 schema | 每租户一个库 |
|---|---|---|---|
| 隔离靠什么 | 每条 SQL 的条件 | 连接的 `search_path` / 当前库 | 数据源路由 |
| 典型事故 | 漏写条件 | 连接归还后 schema 没重置，下个请求用错 | 路由 key 残留，或异步线程取到默认库 |
| 唯一约束 | 必须含租户列 | 不需要 | 不需要 |
| 按 id 越权 | 会发生 | 上下文正确时不会 | 上下文正确时不会 |
| 迁移脚本 | 执行一次 | 每个 schema 都执行，要能续跑并记录进度 | 每个库都执行 |
| 跨租户统计 | 直接查 | 逐个 schema 汇总 | 要汇总库或数仓 |
| 单租户备份恢复 | 难 | 较容易 | 容易 |
| 适合 | 租户多、单租户数据少 | 租户数百以内 | 强合规、大客户 |

MySQL 没有独立于库的 schema，「每租户一个 schema」就是每租户一个 database。

**不管哪种模型都要做**：租户来源可信、异步上下文传递、缓存 / 文件 / 消息 / 锁隔离、功能授权、平台操作审计。

### schema 与独立库的专项检查

- 每次借出连接时设置，**归还时重置**，不能只在切换租户时设置。用 `ConnectionProvider`、`AbstractRoutingDataSource` 等框架扩展点，不要在业务代码里手写。
- 找不到租户时抛异常，不要落到默认 schema 或默认库。`AbstractRoutingDataSource` 设 `lenientFallback = false`；但 key 为 null 时它仍会用默认数据源，所以还要在 `determineCurrentLookupKey` 里对空租户抛异常。
- schema 名不能用绑定参数，拼接前必须从租户表查出，或按白名单格式校验。
- 数据源在**开启事务时**就已确定，事务内切换租户不生效。要先切换，再进入事务方法。
- PgBouncer 事务级连接池下，会话级 `SET search_path` 会串到别的请求，用事务内的 `SET LOCAL`。
- 每个库一个连接池时，总连接数 = 租户数 × 池大小 × 实例数，很容易打满数据库。

## 二、共享表模型的过滤机制

### JPA / Hibernate

| 机制 | 说明 |
|---|---|
| 显式方法 `findByTenantIdAndId` | 最直观，所有版本可用，作为基础 |
| 实体基类带非空 `tenantId` | 只保证写入时有值，不过滤查询，要配合其他机制 |
| `@Filter` | 每个 Session 都要 `enableFilter`，忘了启用就完全不过滤。**默认不作用于按主键加载和 to-one 关联加载**。Hibernate 6.6 可设 `@FilterDef(applyToLoadByKey = true)`（孵化特性）。不处理原生 SQL |
| `@TenantId`（Hibernate 6+，Spring Boot 3） | 配合 `CurrentTenantIdentifierResolver`，自动填充和过滤。原生 SQL 仍要自己写条件 |

`@FilterDef` 的参数类型写法不同：Hibernate 5（Spring Boot 2.x）是 `@ParamDef(name = "tenantId", type = "long")`，Hibernate 6 是 `type = Long.class`。

### MyBatis-Plus 租户插件（TenantLineInnerInterceptor）

用 3.5.3.1 和 3.5.10.1 实测改写结果：

| SQL | 结果 |
|---|---|
| 主表、JOIN 表、`IN` / `EXISTS` 子查询（查询语句的 WHERE 中）、`UNION`、CTE | 会加条件 |
| `SELECT` 列里直接写的标量子查询 | 会加条件 |
| `SELECT` 列里 `CASE WHEN EXISTS (子查询)` | **子查询不加** |
| `HAVING`、`ORDER BY` 里的子查询 | **不加** |
| `UPDATE a JOIN b`、`UPDATE a ... FROM b` | 只给 a 加，**b 不加** |
| `DELETE` 的 `WHERE id IN (子查询)` | 外层加，**子查询不加** |
| `UPDATE ... SET x = (子查询)` | 3.5.3.1 不加，3.5.10.1 会加 |
| `INSERT` 已显式写了租户列 | 保留传入的值 |

- 插件只处理经过 MyBatis 的 SQL，`JdbcTemplate` 不受保护。
- CTE 查询会对外层的 CTE 名也追加租户条件，CTE 必须输出租户列，否则报错。
- `@InterceptorIgnore(tenantLine = "true")` 加在 Mapper 接口上会让整个接口失去保护，只加在单个方法上，并写明原因。
- 升级插件或 JSqlParser 后，用下面的测试重新验证。

只做字段自动填充的拦截器（拦截 `Executor.update`）**不会过滤查询**。看到「租户拦截器」要先确认它做了哪一种。

### GORM

```go
// TenantScope 缺少租户时让查询失败，而不是查全部
func TenantScope(ctx context.Context) func(*gorm.DB) *gorm.DB {
	return func(db *gorm.DB) *gorm.DB {
		tenantID, ok := TenantFromContext(ctx)
		if !ok || tenantID == 0 {
			_ = db.AddError(ErrMissingTenant)
			return db
		}
		return db.Where("tenant_id = ?", tenantID)
	}
}

err := db.WithContext(ctx).Scopes(TenantScope(ctx)).First(&order, id).Error
```

- `Raw`、`Exec` 不经过 Scope；`Preload` 的关联表不会自动带条件。
- 条件用字符串形式。`Where(&Order{TenantID: 0})` 会忽略零值。
- `db.Save(&obj)` 按主键更新全部字段，不带租户条件，还可能把 `tenant_id` 改掉。用 `Model(&Order{}).Scopes(...).Where("id = ?", id).Updates(...)`，并检查 `RowsAffected`。

### PostgreSQL 行级安全（RLS）

数据库层兜底，应用漏写条件也查不到别人的数据：

```sql
ALTER TABLE orders ENABLE ROW LEVEL SECURITY;
-- 表的所有者默认不受限制，应用账号就是所有者时必须加这一句
ALTER TABLE orders FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON orders
    USING (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::bigint)
    WITH CHECK (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::bigint);

-- 每个事务开头设置，事务结束自动失效
SELECT set_config('app.tenant_id', '1001', true);
```

- 没设置租户时查到 0 行，写入报错，属于安全的失败方式。
- 超级用户和带 `BYPASSRLS` 的角色不受限制，应用不能用这类账号连接。
- 会话级 `SET` 会留在连接池的连接上，必须用事务级设置。

## 三、隔离测试怎么写

核心：**造两个租户的数据，以 A 的身份操作 B 的 id，断言失败且 B 的数据没变**。只用一个租户测，漏条件也会通过。

```java
@Test
void 其他租户的订单_查改删都不可见() {
    Long orderOfB = TenantContexts.callAs(TENANT_B, () -> orderService.create(newOrder("B 的订单")));

    TenantContexts.runAs(TENANT_A, () -> {
        assertThrows(NotFoundException.class, () -> orderService.detail(orderOfB));
        assertThrows(NotFoundException.class, () -> orderService.updateRemark(orderOfB, "改掉"));
        orderService.deleteBatch(Collections.singletonList(orderOfB));
        assertTrue(orderService.list(new OrderQuery()).stream()
                .noneMatch(o -> o.getId().equals(orderOfB)));
    });

    // 回到 B 确认数据没被改动或删除，这一步最容易漏
    assertEquals("B 的订单", TenantContexts.callAs(TENANT_B, () -> orderService.detail(orderOfB).getRemark()));
}
```

必测场景：

- [ ] 详情、修改、删除、批量删除传入其他租户的 id
- [ ] 列表、统计、导出、下拉选项只含本租户
- [ ] 新增和修改时传入其他租户的关联 id
- [ ] 请求体、请求头带其他租户的 `tenantId`
- [ ] 清空租户上下文后调用 DAO，应当抛异常
- [ ] A 触发缓存写入后，B 读到的是自己的数据
- [ ] 线程池大小设为 1，先后提交 A、B 的任务，B 取到的是 B
- [ ] 用 A 的 token 查询、下载 B 的导出任务

测试要连真实数据库（Testcontainers 等），mock 掉 DAO 测不出漏条件。自动过滤的项目，可再加一个测试：遍历所有 Mapper 语句，断言最终 SQL 含租户列，平台级表放进白名单。
