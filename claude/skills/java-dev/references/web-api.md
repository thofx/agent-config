# 接口入参、JSON 与分页

Boot 2.x 的注解在 `javax.validation`，3.x 在 `jakarta.validation`。

## 校验什么时候不生效

Boot 2.3 起 `spring-boot-starter-web` 不再包含校验，缺少 `spring-boot-starter-validation` 时注解静默失效。

| 场景 | 正确做法 |
|---|---|
| 请求体 | `@RequestBody @Valid`，失败抛 `MethodArgumentNotValidException` |
| 嵌套对象、集合元素 | 字段上再加 `@Valid`；元素本身不能为空写 `List<@NotNull @Valid Item>` |
| 请求体直接是 `List<Item>` | 类上加 `@Validated`、参数加 `@Valid`；或包一层对象。只写 `@Valid` 在 Spring 6.1 之前不校验元素 |
| `@RequestParam` / `@PathVariable` 上的约束 | Spring 6.1 之前类上必须加 `@Validated`，失败抛 `ConstraintViolationException` |
| Service 方法参数 | 类上加 `@Validated`，且由别的 Bean 调用 |
| 使用分组 `@Validated(Update.class)` | 没写分组的约束**不会**执行。写成 `@Validated({Default.class, Update.class})`，或让分组继承 `Default` |
| 约束写在接口和实现类上 | 只写在接口上。实现类另加约束会抛 `ConstraintDeclarationException` |

- Spring 6.1 起，Controller 参数约束由框架直接校验，抛 `HandlerMethodValidationException`；类上还有 `@Validated` 时仍走旧方式。
- 全局异常处理要覆盖用到的每种异常，否则参数错误会变成 500。

注解本身的坑：

- 除 `@NotNull` / `@NotBlank` / `@NotEmpty` 外，约束遇到 `null` 都算通过。必填又有范围，要写两个。
- 基本类型 `int` 缺字段时是 0，`@NotNull` 不起作用。入参用包装类型。
- `@NotBlank` 只用于字符串，`@NotEmpty` 用于字符串和集合。写在 `Long` 上编译能过，运行时抛 `UnexpectedTypeException`。

## 字段校验速查

| 字段 | 约束 | 不写的后果 |
|---|---|---|
| 数量 | `@NotNull @Min(1)`，加业务上限 | 负数让「扣库存」变成加库存 |
| 金额 | `@NotNull @DecimalMin("0.01") @Digits(integer = 12, fraction = 2)` | 负数或过多小数位进入计算 |
| 每页条数 | `@Min(1) @Max(100)`（上限是经验值） | `size=999999` 拖垮数据库 |
| 页码 | 下限与项目基准一致，见「分页参数」 | 负偏移报错 |
| 百分比 | `@Min(0) @Max(100)` | 看业务是否允许超过 100 |
| 状态、类型 | 枚举，或 `@Pattern` 白名单 | 脏值入库 |
| 字符串 | `@Size(max = 列长度)` | 数据库报错，返回 500 |
| 批量 id | `@NotEmpty @Size(max = 500)` | 空列表或超大 `IN` |

```java
@Data
public class ShipOrderRequest {

    @NotNull
    private Long orderId;

    @NotBlank
    @Size(max = 500)
    private String trackingNo;

    @NotNull
    @Min(1)
    @Max(9999)
    private Integer quantity;

    @Valid
    @NotEmpty
    private List<ShipItem> items;
}
```

Java 16+ 可以用 `record`，约束写在组件上。

校验只管格式。资源是否属于当前用户、状态能否流转，要在 Service 里判断。

## DTO 静默忽略

Boot 默认关闭了 `FAIL_ON_UNKNOWN_PROPERTIES`：请求体里有、DTO 里没有的字段直接丢弃，接口返回 200。自己 `new ObjectMapper()` 则相反，遇到未知字段会抛异常，所以项目里应统一注入同一个 `ObjectMapper`。

```java
// 请求体带了 brandId，但这里没有声明：不报错，也不更新
@Data
public class UpdateProductRequest {
    private String name;
    private BigDecimal price;
}
```

排查「返回 200 但没更新」：

1. 用 `curl -v` 直接调接口，对比请求体与响应体。浏览器里看到的可能已被前端处理过。
2. DTO 有没有这个字段，名字是否完全一致。
3. Service 有没有赋值，对象拷贝有没有跳过它。
4. SQL 有没有更新这一列，selective 更新是否跳过了 `null`。

已有 `PUT /products/{id}/brand` 不代表 `PUT /products/{id}` 也处理了 `brandId`，两处都要看。

**字段名对不上的常见原因（Lombok + Jackson）：**

| 声明 | JSON 字段名 |
|---|---|
| `boolean isDefault` | `default` |
| `Boolean isDefault` | `isDefault` |
| `String xAxis` | `xaxis` |

布尔字段不要以 `is` 开头。单个小写字母开头的字段名，用 `@JsonProperty` 明确指定。

**对象拷贝**（`BeanUtils.copyProperties` 及类似工具）按名字和类型匹配。`Long` 对 `String`、`List<A>` 对 `List<B>` 会静默跳过；源值为 `null` 而目标是基本类型时抛异常。增删字段后，编译器不会提醒你漏了谁。

## 更新接口的语义

写更新接口前先定下「没传」和「传了 `null`」分别是什么意思，并写进接口文档：

| 语义 | 后端做法 | 风险 |
|---|---|---|
| 整体替换：前端提交完整对象 | 先查出原记录，覆盖可编辑字段，再整行更新 | 前端漏传的字段会被清空 |
| 部分更新：`null` 表示不改 | selective 更新 | **无法清空字段**，用户清掉有效期后保存不生效 |
| 部分更新且能清空 | `JsonNullable`、`Map` 接收，或单独的清空接口 | 实现复杂 |

- 集合字段要区分 `null`（不改）和空列表（清空），中间任何一层把空列表转成 `null` 都会改变含义。
- 前端用了新字段而后端没上线时，字段会被静默丢弃。联调时先确认后端版本。
- `Long` 型 id 返回给 JavaScript 会丢精度（超过 2^53），序列化成字符串。

检查清单：

- [ ] 前端能提交的字段，DTO 都有声明
- [ ] 新字段在 Service 有赋值，在 SQL 有写入，在响应里有返回
- [ ] 用真实 JSON 走过一次反序列化，而不只是在测试里 `new` DTO

## 分页参数

不同框架的起始页不同，混用时差一页或报错：

| 框架 | 起始页 |
|---|---|
| Spring Data `PageRequest.of` | 0 |
| PageHelper、MyBatis-Plus `Page` | 1 |

- 一个项目对外只用一种基准，先看现有接口。**转换只发生在一处**，方法注释里写明。
- 全栈 0 基准（Spring Data 项目最省事）：前端传 0，Controller `defaultValue = "0"`，Service 直接 `PageRequest.of(page, size)`。
- 对外 1 基准：Controller `defaultValue = "1"` 加 `@Min(1)`，只在调用 `PageRequest.of(page - 1, size)` 时减一次。使用 `Pageable` 参数时可设 `spring.data.web.pageable.one-indexed-parameters=true`，但返回的 `Page.getNumber()` 仍从 0 开始。

典型错误：Controller 默认值是 1、Service 减 1，前端却从 0 开始传，第一页就变成 -1 抛异常。

检查清单：

- [ ] 前端首页的值、Controller 默认值、Service 转换三处一致
- [ ] 测试了第一页、第二页和超出范围的页
- [ ] 每页条数有上限，排序字段有白名单
