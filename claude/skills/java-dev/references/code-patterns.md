# 消除分支与常用模式

## 先判断要不要改

```
2~3 个简单分支 → 保持 if / else 或三元表达式
多个分支只是「值到值」的映射 → 枚举或 Map
每个分支是一段不同的业务逻辑，且会继续增加 → 策略模式
嵌套 3 层以上 → 先用卫语句拉平，再看是否需要别的
```

只有一个实现时不要建接口和工厂。

## 卫语句

先处理不满足条件的情况并返回，主流程不缩进：

```java
public void ship(Order order) {
    if (order == null) {
        throw new IllegalArgumentException("order 不能为空");
    }
    if (order.getStatus() != OrderStatus.PAID) {
        throw new BusinessException("订单未支付");
    }
    if (order.isShipped()) {
        return;
    }
    doShip(order);
}
```

改写时逐个确认条件取反是否正确。不满足条件时，该静默返回还是该报错，要与原逻辑一致；全部写成 `return` 会把错误藏起来。

## 枚举封装映射

```java
@Getter
@AllArgsConstructor
public enum OrderStatus {
    CREATED(0, "待支付"),
    PAID(1, "已支付"),
    CLOSED(2, "已关闭");

    private static final Map<Integer, OrderStatus> BY_CODE = Arrays.stream(values())
            .collect(Collectors.toMap(OrderStatus::getCode, Function.identity()));

    private final int code;
    private final String label;

    /**
     * 未知编码返回 empty，由调用方决定报错还是展示默认文案
     */
    public static Optional<OrderStatus> of(Integer code) {
        return Optional.ofNullable(code).map(BY_CODE::get);
    }
}
```

- 编码重复时 `toMap` 会在类加载时抛异常，能尽早发现。
- 存库和传输用显式的 `code`，不用 `ordinal()`。
- 不要把未知编码悄悄归到某个正常状态。

## 策略模式

让 Spring 收集实现，不写静态注册表：

```java
public interface PayStrategy {

    PayChannel channel();

    PayResult pay(PayCommand command);
}

@Service
public class PayService {

    private final Map<PayChannel, PayStrategy> strategies;

    public PayService(List<PayStrategy> implementations) {
        // 两个实现声明了同一渠道时，toMap 会让启动失败
        this.strategies = implementations.stream()
                .collect(Collectors.toMap(PayStrategy::channel, Function.identity()));
    }

    public PayResult pay(PayChannel channel, PayCommand command) {
        PayStrategy strategy = strategies.get(channel);
        if (strategy == null) {
            throw new BusinessException("不支持的支付渠道: " + channel);
        }
        return strategy.pay(command);
    }
}
```

为什么不在 `@PostConstruct` 里 `Factory.register("ali", this)`：

- `this` 是原始对象而不是代理，经工厂调用时 `@Transactional`、`@Async` 全部失效。
- 静态 Map 在多个测试上下文之间互相污染，普通 `HashMap` 也不是线程安全的。
- 实现没加载时，`get` 返回 `null`，到调用时才 NPE。

项目里已经有静态工厂时，新增实现沿用它即可，但要检查实现类上有没有依赖代理的注解。

## 随机数

按用途选，不是按线程数选：

| 用途 | 用什么 |
|---|---|
| 验证码、token、密码、抽奖等不能被预测的 | `SecureRandom`，做成 `static final` 复用，它是线程安全的 |
| 抖动、采样、测试数据 | `ThreadLocalRandom.current()` |

- 不要每次 `new Random()`，也不要用 `Random`、`Math.random()` 生成安全相关的值。
- `ThreadLocalRandom.current()` 每次现取，不要存进字段或传给别的线程。
