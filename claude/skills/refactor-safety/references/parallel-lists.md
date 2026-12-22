# 按位置对应的集合：识别信号、写法与测试

SKILL.md 第 5 节的完整示例。场景：导出一行数据，「快递公司」和「快递单号」两列各自用分号拼接，导入方按位置配对。

## 识别信号

| 信号 | 例子 |
|---|---|
| 两个列表从同一个来源派生 | `xs.map(f1)` 和 `xs.map(f2)` |
| 两个列表同时被拼接，或写进相邻的列 | `String.join(";", a)` 和 `String.join(";", b)` |
| 名字天然成对 | `companies/numbers`、`names/ages`、`keys/values`、`questions/answers` |
| 下游按位置读取 | 平台批量导入、Excel 列、CSV、键值对配置 |

同源并且下游按位置读取，就不能单独修改其中一个。

如果业务希望「所有包裹同一家公司时只写一次」，先确认导入方支持，再在**整体判断之后**处理，见下面的 `companyValue`。

## Java

Java 16+ 用 record；Java 8 用普通类，写法相同，把 `company()` 换成 `getCompany()`，`toList()` 换成 `collect(Collectors.toList())`。

```java
import java.util.List;
import java.util.stream.Collectors;

public class ShippingFormatter {

    public record ShippingPackage(String company, String trackingNo) {}

    public record ShippingText(String companies, String numbers) {}

    public static ShippingText format(List<ShippingPackage> packages) {
        // 过滤作用在整个元素上，公司和单号一起留下或一起去掉
        List<ShippingPackage> valid = packages.stream()
                .filter(p -> p.trackingNo() != null && !p.trackingNo().isBlank())
                .toList();
        String numbers = valid.stream().map(ShippingPackage::trackingNo).collect(Collectors.joining(";"));
        return new ShippingText(companyValue(valid), numbers);
    }

    private static String companyValue(List<ShippingPackage> packages) {
        List<String> companies = packages.stream()
                .map(p -> p.company() == null ? "" : p.company())
                .toList();
        boolean single = companies.stream().distinct().count() == 1;
        return single ? companies.get(0) : String.join(";", companies);
    }
}
```

`String.join` 遇到 `null` 元素会输出字面量 `null`，所以先换成空串，同时保住位置。

## Go

```go
package shipping

import "strings"

type Package struct {
	Company    string
	TrackingNo string
}

func Format(packages []Package) (companies, numbers string) {
	companyList := make([]string, 0, len(packages))
	numberList := make([]string, 0, len(packages))
	for _, p := range packages {
		if p.TrackingNo == "" {
			continue
		}
		companyList = append(companyList, p.Company)
		numberList = append(numberList, p.TrackingNo)
	}
	return joinUnlessSame(companyList), strings.Join(numberList, ";")
}

// joinUnlessSame 全部相同时只返回一个，否则按原顺序拼接
func joinUnlessSame(values []string) string {
	for _, v := range values {
		if v != values[0] {
			return strings.Join(values, ";")
		}
	}
	if len(values) == 0 {
		return ""
	}
	return values[0]
}
```

不要用 `valid := packages[:0]` 原地过滤传进来的切片：它和调用方共用底层数组，会改掉调用方的数据。

## TypeScript

```typescript
interface ShippingPackage {
  company: string
  trackingNo: string
}

export function formatShipping(packages: ShippingPackage[]) {
  const valid = packages.filter((p) => p.trackingNo)
  const companies = valid.map((p) => p.company)
  return {
    companies: new Set(companies).size === 1 ? companies[0] : companies.join(';'),
    numbers: valid.map((p) => p.trackingNo).join(';'),
  }
}
```

## 测试必须覆盖的数据

| 输入 | 期望公司 | 期望单号 | 作用 |
|---|---|---|---|
| 顺丰 SF1、顺丰 SF2 | 顺丰 | SF1;SF2 | 同一家只写一次 |
| 顺丰 SF1、圆通 YT2、顺丰 SF3 | 顺丰;圆通;顺丰 | SF1;YT2;SF3 | **关键用例**，只有它能暴露去重错位 |
| 顺丰 SF1、圆通（无单号）、中通 ZT3 | 顺丰;中通 | SF1;ZT3 | 过滤后仍对齐 |
| 空列表 | 空串 | 空串 | 边界 |
