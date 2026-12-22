# 生成下游产物前的完整性校验：清单模板与多语言示例

何时读：导出给下游系统导入的文件、生成对账单、批量推送之前。

场景：导出「发货单」供支付平台导入。下游要求商户号、支付交易号、快递公司、快递单号都不能为空。

## 必填字段清单模板

写代码前先填完这张表：

| 字段 | 层次 | 来源 | 可能为空的路径 | 缺失时怎么办 |
|---|---|---|---|---|
| 商户号 | 依赖配置 | 支付配置表 `merchant_no` | 租户未配置 | 报业务错误，提示去配置页面 |
| 支付交易号 | 外键关联 | 支付记录 `transaction_no`，按订单 ID 关联 | 纯积分支付、测试数据、支付结果未回写 | 列出订单号，整体失败 |
| 快递公司 | 外键关联 | 包裹 `company`，按订单 ID 关联 | 物流未回填、多包裹只填了一部分 | 列出订单号，整体失败 |
| 快递单号 | 外键关联 | 包裹 `tracking_no` | 物流未回填 | 列出订单号，整体失败 |
| 订单号 | 业务字段 | 订单 `order_no` | 数据库非空约束保证 | 不检查 |

## 实现要点

- 校验在生成之前做，不要写完文件再查。
- 一次收集所有问题再抛，不要遇到第一类就返回，否则用户补一项、再导一次、又报下一项。
- 列出的业务 ID 设上限，避免几千个单号撑爆提示。
- 数据量大到不能一次加载时，用一条 SQL 查出缺失的记录（`LEFT JOIN` 加 `IS NULL` 或空串条件），不要为了校验把全部订单读进内存。
- 生成失败时把原始异常作为 cause 记日志，给用户通用提示。

## Java

```java
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.stream.Collectors;

public final class ShippingExportValidator {

    private static final int MAX_LISTED = 20;

    private ShippingExportValidator() {
    }

    public static void validate(String merchantNo, List<Order> orders,
                                Map<Long, Payment> payments, Map<Long, List<Parcel>> parcels) {
        if (isBlank(merchantNo)) {
            throw new BusinessException("未配置支付商户号，请先到支付配置页面填写");
        }
        if (orders.isEmpty()) {
            throw new BusinessException("没有可导出的订单");
        }

        Map<String, List<String>> missing = new LinkedHashMap<>();
        for (Order order : orders) {
            Payment payment = payments.get(order.getId());
            if (payment == null || isBlank(payment.getTransactionNo())) {
                add(missing, "缺少支付交易号", order);
            }
            List<Parcel> list = parcels.get(order.getId());
            if (list == null || list.isEmpty()
                    || list.stream().anyMatch(p -> isBlank(p.getTrackingNo()))) {
                add(missing, "缺少快递单号", order);
            }
            if (list != null && list.stream().anyMatch(p -> isBlank(p.getCompany()))) {
                add(missing, "缺少快递公司", order);
            }
        }
        if (!missing.isEmpty()) {
            throw new BusinessException("无法导出。" + missing.entrySet().stream()
                    .map(e -> describe(e.getKey(), e.getValue()))
                    .collect(Collectors.joining("；")));
        }
    }

    private static void add(Map<String, List<String>> missing, String reason, Order order) {
        missing.computeIfAbsent(reason, k -> new ArrayList<>()).add(order.getOrderNo());
    }

    private static String describe(String reason, List<String> orderNos) {
        String listed = orderNos.stream().limit(MAX_LISTED).collect(Collectors.joining("、"));
        String suffix = orderNos.size() > MAX_LISTED ? " 等 " + orderNos.size() + " 个订单" : "";
        return reason + "：" + listed + suffix;
    }

    private static boolean isBlank(String s) {
        return s == null || s.trim().isEmpty();
    }
}
```

## Go

```go
package shipping

import (
	"fmt"
	"strings"
)

const maxListed = 20

// BusinessError 由统一的错误处理转成用户可见的提示。
type BusinessError struct{ Msg string }

func (e *BusinessError) Error() string { return e.Msg }

func Validate(merchantNo string, orders []Order, payments map[int64]Payment, parcels map[int64][]Parcel) error {
	if strings.TrimSpace(merchantNo) == "" {
		return &BusinessError{"未配置支付商户号，请先到支付配置页面填写"}
	}
	if len(orders) == 0 {
		return &BusinessError{"没有可导出的订单"}
	}

	var noTxn, noTracking, noCompany []string
	for _, o := range orders {
		// 不存在的键返回零值，TransactionNo 为空，一并覆盖
		if strings.TrimSpace(payments[o.ID].TransactionNo) == "" {
			noTxn = append(noTxn, o.OrderNo)
		}
		list := parcels[o.ID]
		trackingMissing, companyMissing := len(list) == 0, false
		for _, p := range list {
			trackingMissing = trackingMissing || strings.TrimSpace(p.TrackingNo) == ""
			companyMissing = companyMissing || strings.TrimSpace(p.Company) == ""
		}
		if trackingMissing {
			noTracking = append(noTracking, o.OrderNo)
		}
		if companyMissing {
			noCompany = append(noCompany, o.OrderNo)
		}
	}

	var problems []string
	for _, m := range []struct {
		reason   string
		orderNos []string
	}{
		{"缺少支付交易号", noTxn},
		{"缺少快递单号", noTracking},
		{"缺少快递公司", noCompany},
	} {
		if len(m.orderNos) > 0 {
			problems = append(problems, describe(m.reason, m.orderNos))
		}
	}
	if len(problems) > 0 {
		return &BusinessError{"无法导出。" + strings.Join(problems, "；")}
	}
	return nil
}

func describe(reason string, orderNos []string) string {
	if len(orderNos) <= maxListed {
		return reason + "：" + strings.Join(orderNos, "、")
	}
	return fmt.Sprintf("%s：%s 等 %d 个订单", reason, strings.Join(orderNos[:maxListed], "、"), len(orderNos))
}
```

## TypeScript（Node.js）

```typescript
export class BusinessError extends Error {}

const MAX_LISTED = 20
const isBlank = (s?: string | null) => !s || s.trim() === ''

export function validateShippingExport(
  merchantNo: string | null,
  orders: Order[],
  payments: Map<string, Payment>,
  parcels: Map<string, Parcel[]>,
): void {
  if (isBlank(merchantNo)) throw new BusinessError('未配置支付商户号，请先到支付配置页面填写')
  if (orders.length === 0) throw new BusinessError('没有可导出的订单')

  const missing = new Map<string, string[]>()
  const add = (reason: string, orderNo: string) =>
    missing.set(reason, [...(missing.get(reason) ?? []), orderNo])

  for (const order of orders) {
    if (isBlank(payments.get(order.id)?.transactionNo)) add('缺少支付交易号', order.orderNo)
    const list = parcels.get(order.id) ?? []
    if (list.length === 0 || list.some((p) => isBlank(p.trackingNo))) add('缺少快递单号', order.orderNo)
    if (list.some((p) => isBlank(p.company))) add('缺少快递公司', order.orderNo)
  }

  if (missing.size > 0) {
    const detail = [...missing].map(([reason, nos]) => {
      const suffix = nos.length > MAX_LISTED ? ` 等 ${nos.length} 个订单` : ''
      return `${reason}：${nos.slice(0, MAX_LISTED).join('、')}${suffix}`
    })
    throw new BusinessError(`无法导出。${detail.join('；')}`)
  }
}
```

校验通过后再生成文件，流式写法见 streaming-export-safety。
