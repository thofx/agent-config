---
name: multi-tenant-safety
description: 防止租户越权和数据串租户。当代码涉及 tenantId、TenantContext、租户拦截器或过滤器、X-Tenant-Code，或在多租户系统里写按 id 查改删、异步任务、缓存、导出、管理员跨租户操作时触发。
---

# 多租户隔离安全

项目自身规范优先于本技能。动手前先弄清三件事：
1. **隔离模型**：共享表加租户字段、每租户一个 schema，还是每租户一个库。
2. **过滤由谁负责**：框架自动追加，还是 DAO / Service 显式写。两种都有时，以项目现有写法为准。
3. **哪些表是平台级的**：租户表、权限定义、公共字典不按租户过滤，但写入要限制平台管理员。

**何时读 references**
- `references/isolation-models.md`：选型或判断隔离模型差异；使用 Hibernate `@Filter`、MyBatis-Plus 租户插件、GORM、PostgreSQL 行级安全时；写隔离测试时。
- `references/multi-lang-examples.md`：写功能级授权（注解、中间件、Guard）、前端 403 处理、租户下拉选择时。

---

## 陷阱 1：信任客户端传来的租户标识

请求头 `X-Tenant-Code`、URL、请求体里的 `tenantId` 都能随意伪造。已登录请求的租户只能来自**校验过的 token 或会话**；客户端传的值只做路由，并且要和 token 比对。

```java
// 需要登录的接口
Long tokenTenantId = authUser.getTenantId();
if (tokenTenantId == null) {
    // 不能因为 token 里没有租户就退回去信任请求头
    throw new UnauthorizedException();
}
String code = request.getHeader("X-Tenant-Code");
if (code != null && !tokenTenantId.equals(tenantService.requireIdByCode(code))) {
    throw new TenantMismatchException();
}
TenantContext.setTenantId(tokenTenantId);
```

- 登录前的公开接口（登录页配置、公开下载）只能靠编码或域名定位租户，返回内容必须限定为公开信息。
- 查询参数对象里不要有 `tenantId` 字段，避免被 JSON 绑定覆盖。新增、修改时也要忽略请求体里的 `tenantId`。
- 网关解析 token 后用请求头向下游传租户时，网关必须先删掉外部传入的同名头，下游不能被绕过网关直接访问。

---

## 陷阱 2：按 id 查、改、删漏了租户条件

最常见的越权。攻击者把 URL 里的 id 换成别人的就能读写。**有全局过滤也不能放松**：Hibernate `@Filter` 默认不作用于按主键加载，`findById`、`getReferenceById` 会直接绕过。

```java
// 错误：只按主键
Order order = orderRepository.findById(id).orElse(null);
orderMapper.deleteByPrimaryKey(id);

// 正确：租户和 id 一起作为条件，一条 SQL 完成
Optional<Order> order = orderRepository.findByTenantIdAndId(tenantId, id);
int affected = orderMapper.deleteByTenantAndIds(tenantId, ids);
```

- **更新和删除的 SQL 本身要带租户条件**，不能只靠前面 `select` 校验一次。批量操作也不要循环校验，那会变成 N+1。
- 请求里的**关联 id 同样要校验**：下单时传的 `addressId`、`productId`、`deptId` 可能属于别的租户。
- 修 N+1、改批量查询时最容易丢租户条件：`findAllById(ids)` 不带租户，用 `findByTenantIdAndIdIn`。
- 检查影响行数。单条更新影响 0 行时返回「不存在」，不要静默成功。

### 嗅探信号

```bash
# 裸的按主键操作，逐个确认是不是平台级表
grep -rnE '\.(findById|getOne|getById|getReferenceById|findAllById|deleteById)\(' --include=*.java src/main
grep -rnE '(selectByPrimaryKey|updateByPrimaryKey\w*|deleteByPrimaryKey|selectBatchIds|selectById|updateById)\(' --include=*.java src/main
# 缺少租户感知方法的 Repository（误报少时可以放进 CI，命中即构建失败）
grep -rL 'TenantId' --include=*Repository.java src/main
# 手写 SQL 里没提到租户的 Mapper
grep -rL 'tenant_id' --include=*Mapper.xml src/main
# Go
grep -rnE '\.(First|Take|Delete|Save)\(&' --include=*.go .
```

---

## 陷阱 3：以为全局过滤覆盖了所有 SQL

自动过滤能防遗漏，但每种实现都有盲区。下面这些地方必须**手工核对最终执行的 SQL**：

| 写法 | 风险 |
|---|---|
| 原生 SQL、`JdbcTemplate`、`@Query(nativeQuery = true)`、GORM `Raw` / `Exec` | 多数机制完全不处理 |
| JOIN、子查询、CTE、`UPDATE ... JOIN` | 主表加了条件，关联表可能没加 |
| `SELECT` 里的 `CASE WHEN EXISTS(...)`、`HAVING`、`ORDER BY` 子查询 | 实测 MyBatis-Plus 3.5.3.1 和 3.5.10.1 都不改写 |
| `INSERT` 时已显式给了租户列 | 插件保留传入值，等于信任调用方 |
| 忽略注解、忽略表名单 | 为一个接口加的忽略，会影响所有调用该方法的地方 |

### 条件静默丢失

租户值为 null 或 0 时，有些 ORM 会**丢掉这个条件而不是报错**，查询变成跨租户：

- 通用 Mapper（tk.mybatis）：`andEqualTo("tenantId", null)` 默认被跳过。
- GORM：`Where(&Order{TenantID: 0})` 忽略零值字段。
- MyBatis XML：`<if test="tenantId != null">` 包住租户条件。
- `OR` 逃逸：GORM 的 `.Or(...)`、tk.mybatis 的 `example.or()` 生成 `tenant_id = 1 AND a = 1 OR b = 2`，OR 后面不受租户限制。整组 OR 必须放进括号。

做法：取租户统一走 `requireTenantId()`，为空直接抛异常，让 SQL 发不出去；租户条件永远不放在可选分支里。

---

## 陷阱 4：异步与定时任务的上下文丢失或残留

上下文放在 `ThreadLocal` 时，换线程有两种后果：取不到租户（报错或查全部），或**取到上一个任务的租户**，后者更危险。

- 请求结束必须在 `finally` 里清理，Web 容器的线程会复用。
- `InheritableThreadLocal` 和未包装的 `TransmittableThreadLocal` 只在**线程创建时**复制一次。线程池复用线程后，B 租户的任务会读到 A 租户。每次提交都要传递并还原：`TaskDecorator`、`TtlRunnable`，或把 `tenantId` 当参数传。
- 自己 `new` 的线程池、`CompletableFuture` 默认池、`parallelStream`、`Timer` 都不会自动带上装饰器。
- 定时任务没有请求上下文。先查租户列表，再逐个租户设置、执行、还原；一个租户失败不能中断其他租户。
- 消息消费者从**消息体**取租户并设置上下文，不能依赖生产者线程。
- Go：租户放 `context.Context`，显式往下传。起 goroutine 时用 `context.WithoutCancel(ctx)` 保留值；不要用 `context.Background()`，租户会丢。

```java
/** 在指定租户下执行，结束后恢复原来的上下文 */
public static void runAs(Long tenantId, Runnable action) {
    Long previous = TenantContext.getTenantId();
    TenantContext.setTenantId(Objects.requireNonNull(tenantId, "tenantId"));
    try {
        action.run();
    } finally {
        if (previous == null) {
            TenantContext.clear();
        } else {
            TenantContext.setTenantId(previous);
        }
    }
}
```

---

## 陷阱 5：数据库以外的地方没隔离

独立 schema、独立库的项目也逃不掉这一节，因为这些资源通常是共用的。

| 资源 | 要求 |
|---|---|
| 缓存 key | 含租户标识；`@Cacheable` 的 key 显式写租户。登录态、匿名、不同角色看到的数据不同时也要分开 |
| 对象存储 | 路径以租户开头；下载时按文件记录校验租户，不能只凭路径或 URL。预签名 URL 见 storage-url-safety |
| 导出文件、异步任务 | 任务记录存租户和创建人；查进度、下载结果都要校验，只凭 taskId 不够 |
| 消息、事件、Webhook | 消息体带租户；回调按签名确定租户，不信回调参数 |
| 搜索引擎、数仓、日志检索 | 查询层同样强制加租户条件 |
| 分布式锁、限流、流水号 | key 含租户，否则一个租户会挡住其他租户 |
| WebSocket / SSE | 频道名含租户，订阅时校验 |

---

## 陷阱 6：功能权限不等于数据权限

两个维度要分别校验：
- **功能级**：这个租户、角色、套餐能不能用这个功能。
- **数据级**：这条数据是不是你的。

前端隐藏按钮只是体验优化。知道接口路径就能用 curl 直接调用，**后端入口必须独立校验**。反过来，有「导出订单」权限的人，也只能导出本租户、本人数据范围内的订单。

| 授权依据 | 实现 |
|---|---|
| 套餐、功能开关 | 入口校验「租户是否启用该功能」，查功能配置表 |
| 角色 | `@PreAuthorize`、Casbin、中间件 |
| 少数租户专属 | 也做成功能开关，不要把租户编码写死在代码里 |

1~2 个接口直接在入口 `if` 校验；3 个以上有同样限制时再抽注解或中间件（经验值）。完整示例见 references。

---

## 陷阱 7：平台管理员跨租户操作

- 使用独立的接口和方法名（如 `listAcrossTenants`、`getByIdInTenant`），不要在业务接口里写 `if (isAdmin) 跳过过滤`。
- 目标租户由参数显式指定，入口校验平台级权限；租户管理员不等于平台管理员。
- 绕过过滤的范围尽量小，用 `runAs` 或忽略块包住，在 `finally` 里恢复。
- 写审计日志：操作人、操作人所属租户、目标租户、动作、对象 id。只读查看客户数据也要记。
- 代登录（以客户身份查看）时，token 里同时保留真实操作人。

---

## 陷阱 8：约束与响应

**唯一约束要含租户**：`UNIQUE (tenant_id, account)`，否则 A 租户用过的账号 B 租户不能用，报错还会泄露存在性。
- 租户列必须 `NOT NULL`。PostgreSQL 和 MySQL 的唯一索引都允许多个 NULL。
- 有软删除时：PostgreSQL 用部分唯一索引 `... WHERE deleted = 0`；MySQL 没有部分索引，把删除标记改成「未删为 0，已删为该行 id」再放进唯一索引。

**403 还是 404**：

| 情况 | 返回 |
|---|---|
| 访问其他租户的资源 id | 404，与真不存在的响应完全一致，不暴露资源存在 |
| 请求头租户与 token 不一致 | 403 + 专用业务码（如 `TENANT_MISMATCH`） |
| 登录了但没有该功能的权限 | 403 + 可读原因 |

---

## 前端配合

- 只处理 401、忽略 403，用户会看到空白页。403 必须给出明确提示。
- **按业务码区分两种 403**：租户不匹配才清登录态并跳登录页；无功能权限只提示。不要用 `message.includes('租户')` 判断，「当前租户未开通此功能」会把用户踢下线。完整拦截器见 `references/multi-lang-examples.md`。
- 切换租户时清空前端缓存的列表、Pinia 状态和未完成的请求，避免旧租户的响应晚到后覆盖页面。
- 管理后台的租户字段**用下拉选择，禁止手输 ID**。选项显示「名称 / 编码」，选中后自动带出关联字段；列表展示租户名称而不是 ID。

---

## 检查清单

- [ ] 租户来自认证结果；请求头只做路由，并和 token 比对；token 无租户时拒绝
- [ ] 按 id 的查、改、删都带租户条件，关联 id 也校验了归属
- [ ] 手写 SQL、JOIN、子查询逐条看过最终 SQL；OR 条件加了括号
- [ ] 租户为空时抛异常，不会退化成查全部
- [ ] 异步、定时、消息消费都设置并还原了租户上下文
- [ ] 缓存 key、文件、导出任务、锁、频道都含租户并校验
- [ ] 限定开放的功能在后端入口校验，用 curl 绕过界面试过
- [ ] 跨租户操作走独立接口，有平台权限校验和审计
- [ ] 唯一索引含租户，租户列非空
- [ ] 有两个租户的隔离测试（写法见 `references/isolation-models.md`）
