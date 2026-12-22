---
name: refactor-safety
description: 重构、提取组件、合并分支、改名、改签名、拆分服务、调整字段映射（dataIndex、枚举、rowKey）或写外部数据同步时触发。先读原代码列清单再动手，防止丢列、丢分支、字段名靠猜、索引错位、循环依赖和人工修改被覆盖。
---

# 重构与字段映射安全

项目自身规范优先于本技能；动手前先看项目用的框架版本和现有写法。

重构的定义是**行为不变**。最常见的事故不是写错新代码，而是没发现旧代码里有什么。

## 1. 流程

1. **完整读原代码**。每个 `if/else/switch` 分支都要读到，不能读完一个就推测另一个「应该差不多」，也不能凭会话里的记忆写。原代码已被改掉时用 `git show <提交>:<路径>` 取回。
2. **列清单**（第 2 节），这是后面核对的依据。
3. **找全调用点**（第 3 节）。
4. **分开提交**：先提交行为不变的重构，再提交行为改动。途中发现 bug，记下来单独改；混在一起，出问题时无法判断是重构漏了还是改动本身错了。
5. **逐项核对并实际运行**（第 10 节），把对比结果告诉用户。

## 2. 清单里要有什么

| 对象 | 逐项记录 |
|---|---|
| 表格 | 列数、顺序、列名、字段、宽度/对齐/固定、排序筛选、自定义渲染、显示条件 |
| 条件分支 | 每个分支各自的列、字段、副作用，包括没有 `else` 时的隐含行为 |
| 数据结构 | 字段数、名称、类型、是否可空、默认值、序列化名（`@JsonProperty`、json tag） |
| 函数 | 返回值、抛出的异常、默认参数、副作用（写缓存、发消息、日志、埋点）、事务和锁的范围 |
| 组件 | props、emits、插槽、暴露的方法、初始化时机、样式作用域 |

合并两个分支前先做对比表，差异要逐条给出去向：

| A 类用户 | B 类用户 | 合并后 |
|---|---|---|
| 订单编号 | 订单编号 | 不变 |
| 订单日期 | 创建时间 | 标题按类型显示，字段也不同，分别取值 |
| 数量 | 无 | 仅 A 显示 |

改名和类型变化也写进表里，例如 `date → createdAt`。结果里要能说出「原来 6 列，现在 6 列，删除 0，新增 0」。

## 3. 改名、改签名前找全调用点

LSP 的 Find References 只能找到代码引用。下面这些要另外全文搜索旧名字：

- 字符串：`dataIndex`、`prop`、排序字段、权限码、事件名、路由名、缓存 key、配置项
- 反射和注解：`@Value`、SpEL、`BeanUtils.copyProperties`（字段名不一致会静默不拷贝）、`Class.forName`
- MyBatis XML 的 `resultMap`、`#{}`、`<if test>`；模板引擎；i18n 词条 key；SQL 脚本；定时任务和工作流里登记的类名、方法名
- 仓库之外：前端、下游服务、报表、已落库的历史值（枚举名、类名、JSON 字段）

对外接口、消息、缓存、数据库里的名字不能一步改掉：先新旧并存，等调用方迁完再删旧的。

## 4. 字段名必须取证，不能推测

**这是最隐蔽的错误**：类型里有几个相似字段，选错了也能通过编译，页面只是显示空白或 `Invalid Date`。

```typescript
interface OrderHistory {
  id: string
  createdAt: string
  // 可选，后端多数情况不返回
  changedAt?: string
  operationType: string
  // 早期字段，已不再赋值
  changeType?: string
}
```

取证顺序：接口的真实响应（Network 面板、接口测试）→ 后端 DTO 与序列化名 → 原代码实际用的字段。前端类型定义只能参考，它可能是当初猜着写的。几个来源不一致时停下来说明，不要挑一个看着像的。

- 相似字段并存时，优先用必有值的，并确认库里真的有数据。
- `dataIndex: 'changedAt'` 这类字符串 key、`any`、`Record<string, unknown>`、`as` 断言、`Map<String, Object>`，类型检查都查不出错，只能运行验证。
- **列表的 key 不能用可选字段**。`row.changedAt` 为空时所有行的 key 都是 `undefined`；拼上 index 虽然不重复，但排序、翻页、删除后 key 会对到别的行，勾选和展开状态随之错位。用必填且唯一的 `id`。
- `new Date(undefined)` **不会抛异常**，`try/catch` 拦不住，要判断结果：

```typescript
function formatTime(value?: string | null): string {
  if (!value) return '-'
  const date = new Date(value)
  return Number.isNaN(date.getTime()) ? value : date.toLocaleString('zh-CN')
}
```

### 枚举映射必须完整

重构时常见的错误是把 10 个取值简化成「创建 / 更新 / 删除」3 个。从后端枚举定义和库里实际值（`SELECT DISTINCT`）两边取全集，逐个核对文本、颜色和大小写（`UPLOAD` 与 `Upload` 不同）。

```typescript
type OperationType = 'UPLOAD' | 'OCR_SUCCESS' | 'OCR_FAILED' | 'MANUAL_EDIT' | 'DELETE'

// 用 Record 而不是普通对象，漏一个取值就编译报错
const operationMap: Record<OperationType, { text: string; type: string }> = {
  UPLOAD: { text: '上传', type: 'primary' },
  OCR_SUCCESS: { text: '识别成功', type: 'success' },
  OCR_FAILED: { text: '识别失败', type: 'danger' },
  MANUAL_EDIT: { text: '手动编辑', type: 'warning' },
  DELETE: { text: '删除', type: 'danger' },
}

// 后端可能先上线新值，未知值显示原文，不能显示空白或报错
function operationOf(value: string) {
  return operationMap[value as OperationType] ?? { text: value, type: 'info' }
}
```

## 5. 按位置对应的集合不能单独去重或过滤

两个列表从同一来源派生，下游又按下标配对（Excel 相邻列、分号拼接的导入文件、`names` 与 `values`），它们就是一个整体。只对其中一个做 `distinct` / `filter` / `sort`，后面的全部错位：

```java
// 包裹：顺丰 SF1、圆通 YT2、顺丰 SF3
// 得到「顺丰;圆通」，只剩 2 段
String companies = packages.stream().map(p -> p.getCompany()).distinct().collect(Collectors.joining(";"));
// 得到「SF1;YT2;SF3」，有 3 段，导入方按位置配对时第 3 个单号没有公司
String numbers = packages.stream().map(p -> p.getTrackingNo()).collect(Collectors.joining(";"));
```

- 临时改法：要么都处理，要么都不处理。
- 根治：合成一个元素列表（record / struct / interface），过滤、排序都作用在整个元素上。超过 3 个字段必须这样做。
- 这类 bug 只在数据有重复值或空值时出现，测试数据必须包含「同一公司、多个包裹、中间隔着别家」。

三种语言的完整写法和测试见 `references/parallel-lists.md`。

## 6. 拆分服务与提取公共代码

**先提取共享方法，再拆子服务。** 直接拆，子服务会反过来调父服务，形成循环依赖。拆之前扫一遍父服务，把会被多个子服务用到的方法先移到独立的类里。第一个子服务出现循环后，后面的都会遇到同一个问题，应当立即提取，不要逐个打补丁。

| 方案 | 何时用 |
|---|---|
| 共享方法移到独立类，父子都依赖它 | 首选 |
| 把需要的能力作为函数参数传入 | 只有一两处回调 |
| `@Lazy` 注入 | 应急，留 TODO 说明原因 |

- Spring Boot 2.6+ 默认禁止所有循环引用；更早版本里字段注入的循环能启动，升级时才报错。不要用 `spring.main.allow-circular-references=true` 掩盖。
- Spring 的方法移到新类后，重新检查 `@Transactional`、`@Async`、`@Cacheable`：同类内部调用原本不经过代理，移出去以后开始生效，行为会变，反过来也一样。
- Go 的包循环是编译错误，提取公共包或在使用方定义接口。TypeScript 的模块循环编译能过，运行时可能拿到 `undefined`。Vue 组件互相引用用异步组件。

## 7. 提取组件和状态

对照 `references/ui-refactor.md` 里的例子，四类高发问题：

- **容器的 header / footer 被简化**：标题区里按条件显示的编辑、保存、取消按钮，底部的下载、导出按钮。按钮数量、显示条件、组件库组件（不能退化成原生 `<button>`）都要对上。
- **复杂渲染被换成一个字段**：原来 80 行的 diff 渲染，被换成 `changeSummary`，而这个字段在库里一直是空的。渲染函数超过 20 行（经验值）或含 `JSON.parse` 时，原样搬走，不要顺手简化。
- **初始化时机**：提取 `openDialog()` 时加了「打开前清空」，把调用方刚设好的值清掉。清空放在关闭时，初始值用参数传入。Service 方法新加默认值也属于这一类。
- **Vue 的边界变化**：`scoped` 样式不再作用到子组件内部；父组件的 `ref` 拿不到子组件内部元素；`v-if` 从父组件移进子组件内部后，子组件不再随它销毁重建，`setup` 和 `onMounted` 只执行一次。

## 8. 同类问题：找全，但不要散弹式修改

发现一处 bug，先全局搜索同样的写法，一次列出所有受影响的位置，不要等用户逐个报。

出现下面的信号，说明该抽公共方法，而不是继续复制补丁：

- 同一个 private 方法出现在 3 个以上的类里
- 修好一个接口，用户又报另一个接口同样的问题
- diff 里 5 个以上文件是相同的改动

抽取时保持职责单一、名字说清用途（如 `ImageUrlResolver`）。如果范围明显超出用户的要求，先报告位置清单，再问要不要一起改。

## 9. 从外部系统同步数据

每次同步都直接覆盖，会造成两种静默的数据丢失：

- **源端缺值，把已有值清空**：这次没返回分类，`setCategoryId(null)` 就抹掉了原值。
- **用户改过的值被覆盖**：用户把「家居」改成「办公用品」，下次同步又变回「家居」。

做法是记住上次同步写入的值（`last_category_id`），当前值仍等于它才覆盖：

| 源端值 | 当前值与上次同步值 | 处理 |
|---|---|---|
| 缺失 | 任意 | 不动 |
| 有值 | 相等（包括首次同步时都为空） | 覆盖，并更新上次同步值 |
| 有值 | 不等 | 用户改过，跳过并记日志，不更新上次同步值 |

不允许用户编辑的字段（外部单号、外部状态）、每次重算的统计值、明确以外部为准的主数据，直接覆盖即可。源端返回空列表时先确认不是接口失败，再考虑删除本地数据。实现代码、老数据补值和并发处理见 `references/sync-overwrite.md`，写同步逻辑前先读。

## 10. 验证

类型检查和 lint 通过是必要条件，不是充分条件。按改动类型选：

- **没有测试的旧逻辑**：先写特征测试，把当前输出（包括看着奇怪的）固定下来，再重构。
- **数据处理、导出、SQL**：同一份输入，重构前后各跑一次，`diff` 输出文件或结果集。
- **界面**：同一份数据，重构前后各截一张图对比；数据要覆盖每个分支、每种枚举值和空值。
- 页面上逐项找：`Invalid Date`、`undefined`、`null`、`[object Object]`、不该空白的列、控制台的重复 key 警告。

汇报时给出对比：原有几项、现在几项、合并了什么、条件显示了什么、删除和新增了什么，以及哪些项实际运行验证过，哪些没有。
