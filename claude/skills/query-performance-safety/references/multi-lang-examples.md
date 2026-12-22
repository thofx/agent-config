# 查询性能安全：多语言示例

## 一、批量查询替代 N+1

### Java：Spring Data JPA

```java
public interface UserRepository extends JpaRepository<User, Long> {
    List<User> findByTenantIdAndIdIn(Long tenantId, Collection<Long> ids);
}

public interface OrderRepository extends JpaRepository<Order, Long> {
    // to-one 关联可以直接 fetch，并且能和分页一起用
    @EntityGraph(attributePaths = "user")
    Page<Order> findByTenantIdAndStatus(Long tenantId, Integer status, Pageable pageable);
}
```

组装写法见 SKILL.md 陷阱 1。

### Java：MyBatis

```xml
<select id="listByIds" resultType="com.example.user.UserEntity">
    SELECT id, name, status
    FROM users
    WHERE tenant_id = #{tenantId}
      AND id IN
      <foreach collection="ids" item="id" open="(" separator="," close=")">#{id}</foreach>
</select>
```

不要用 `<if>` 包住 IN 条件，空列表由 Java 侧提前返回。

### Go：GORM

```go
// 方式一：Preload，GORM 会额外发一条 IN 查询
err := db.WithContext(ctx).
	Preload("User").
	Where("tenant_id = ? AND status = ?", tenantID, status).
	Find(&orders).Error

// 方式二：显式批量
userMap := make(map[uint64]User, len(users))
for _, u := range users {
	userMap[u.ID] = u
}
```

`Preload` 的 IN 列表不会自动分批，主记录很多时用方式二加分批。`Preload` 的关联查询也不会自动带上租户条件，需要时写 `Preload("User", "tenant_id = ?", tenantID)`。

### Python：SQLAlchemy 2.0

```python
from sqlalchemy import select
from sqlalchemy.orm import joinedload, selectinload

# 多对一用 joinedload；一对多用 selectinload，避免行数膨胀
stmt = select(Order).where(Order.tenant_id == tenant_id).options(joinedload(Order.user))
orders = session.scalars(stmt).all()

# 显式批量
user_ids = {o.user_id for o in orders if o.user_id is not None}
users = session.scalars(select(User).where(User.tenant_id == tenant_id, User.id.in_(user_ids)))
user_map = {u.id: u for u in users}
```

### Node.js：Prisma

```typescript
const orders = await prisma.order.findMany({
  where: { tenantId },
  include: { user: true },
});

// 显式批量
const userIds = [...new Set(orders.map((o) => o.userId))];
const users = await prisma.user.findMany({ where: { tenantId, id: { in: userIds } } });
const userMap = new Map(users.map((u) => [u.id, u]));
```

---

## 二、循环内 DTO 转换的三种修法

问题代码：`convertToDTO()` 内部查分类、供应商、图片、价格，列表里每行调用一次。

### 策略 A：先筛选，再转换

适合查重、分组这类最终只展示少量数据的接口。

```java
// 阶段 1：用 entity 分组，不触发任何查询
Map<String, List<Product>> grouped = products.stream()
        .collect(Collectors.groupingBy(p -> normalize(p.getName() + p.getSpec())));
grouped.values().removeIf(list -> list.size() < 2);

// 阶段 2：只为留下来的数据批量加载关联
Set<Long> categoryIds = grouped.values().stream()
        .flatMap(List::stream)
        .map(Product::getCategoryId)
        .filter(Objects::nonNull)
        .collect(Collectors.toSet());
Map<Long, String> categoryNames = loadCategoryNames(tenantId, categoryIds);

// 阶段 3：转换时只查 Map
Map<String, List<ProductDTO>> result = new HashMap<>();
grouped.forEach((key, list) -> result.put(key, list.stream()
        .map(p -> toLightweightDTO(p, categoryNames))
        .collect(Collectors.toList())));
```

### 策略 B：按场景区分 DTO

列表和查重用轻量 DTO，只填页面真正展示的字段；详情才用完整 DTO。

```java
private ProductDTO toLightweightDTO(Product p, Map<Long, String> categoryNames) {
    ProductDTO dto = new ProductDTO();
    dto.setId(p.getId());
    dto.setName(p.getName());
    dto.setCategoryName(p.getCategoryId() == null ? null : categoryNames.get(p.getCategoryId()));
    return dto;
}
```

轻量 DTO 没填的字段返回 null 会被误认为没有数据。最好用单独的类型，让字段根本不出现。

### 策略 C：提供批量版转换方法

适合列表必须返回完整 DTO 的接口。把单条版删掉或改成调用批量版，防止再被循环调用。

```java
public List<ProductDTO> convertToDTOs(Long tenantId, List<Product> products) {
    if (products.isEmpty()) {
        return Collections.emptyList();
    }
    Set<Long> productIds = products.stream().map(Product::getId).collect(Collectors.toSet());
    Map<Long, List<ProductImage>> images = loadImages(tenantId, productIds).stream()
            .collect(Collectors.groupingBy(ProductImage::getProductId));
    return products.stream()
            .map(p -> toDTO(p, images.getOrDefault(p.getId(), Collections.emptyList())))
            .collect(Collectors.toList());
}
```

---

## 三、IN 分批

### Java

```java
private static final int IN_BATCH_SIZE = 500;

/** 去重后分批查询并合并，空集合不发 SQL */
static <T, R> List<R> queryInBatches(Collection<T> ids, Function<List<T>, List<R>> query) {
    List<T> distinct = new ArrayList<>(new LinkedHashSet<>(ids));
    List<R> result = new ArrayList<>();
    for (int i = 0; i < distinct.size(); i += IN_BATCH_SIZE) {
        List<T> batch = distinct.subList(i, Math.min(i + IN_BATCH_SIZE, distinct.size()));
        result.addAll(query.apply(batch));
    }
    return result;
}

// 用法
List<User> users = queryInBatches(userIds, batch -> userRepository.findByTenantIdAndIdIn(tenantId, batch));
```

项目里已有 Guava 时用 `Lists.partition`，Commons Collections 4 用 `ListUtils.partition`。

### 聚合分批

```java
/** SUM 可以逐批相加；空批次返回 null，要判断 */
static <T> long sumInBatches(Collection<T> ids, Function<List<T>, Long> sumQuery) {
    long total = 0L;
    for (Long v : queryInBatches(ids, batch -> Collections.singletonList(sumQuery.apply(batch)))) {
        if (v != null) {
            total += v;
        }
    }
    return total;
}
```

金额用 `BigDecimal` 累加。`AVG` 不能对各批的平均值再求平均。

### Go

```go
const inBatchSize = 500

func findUsersByIDs(ctx context.Context, db *gorm.DB, tenantID uint64, ids []uint64) ([]User, error) {
	ids = slices.Compact(slices.Sorted(slices.Values(ids)))
	var all []User
	for batch := range slices.Chunk(ids, inBatchSize) {
		var users []User
		err := db.WithContext(ctx).
			Where("tenant_id = ? AND id IN ?", tenantID, batch).
			Find(&users).Error
		if err != nil {
			return nil, fmt.Errorf("批量查询用户: %w", err)
		}
		all = append(all, users...)
	}
	return all, nil
}
```

`slices.Chunk`、`slices.Sorted` 需要 Go 1.23+；更早的版本用下标切片，或 `github.com/samber/lo` 的 `lo.Chunk`、`lo.Uniq`。

### Python

```python
IN_BATCH_SIZE = 500

def find_users_by_ids(session, tenant_id: int, ids: list[int]) -> list[User]:
    unique_ids = list(dict.fromkeys(ids))
    result: list[User] = []
    for i in range(0, len(unique_ids), IN_BATCH_SIZE):
        batch = unique_ids[i:i + IN_BATCH_SIZE]
        result.extend(session.scalars(
            select(User).where(User.tenant_id == tenant_id, User.id.in_(batch))
        ))
    return result
```

---

## 四、有边界的树遍历

### Java

```java
private static final int MAX_DEPTH = 5;
private static final int MAX_TOTAL_NODES = 5000;

public Descendants collectDescendants(Long tenantId, Long rootId) {
    List<Node> found = new ArrayList<>();
    // 根节点也放进去，防止环把根再收集一遍
    Set<Long> visited = new HashSet<>();
    visited.add(rootId);
    List<Long> level = Collections.singletonList(rootId);
    for (int depth = 1; depth <= MAX_DEPTH && !level.isEmpty(); depth++) {
        List<Long> next = new ArrayList<>();
        for (int i = 0; i < level.size(); i += IN_BATCH_SIZE) {
            List<Long> batch = level.subList(i, Math.min(i + IN_BATCH_SIZE, level.size()));
            int remaining = MAX_TOTAL_NODES - found.size();
            // 多取 1 条，用来判断是否超限
            List<Node> children = nodeRepository.findChildren(tenantId, batch, remaining + 1);
            for (Node child : children) {
                if (found.size() < MAX_TOTAL_NODES && visited.add(child.getId())) {
                    found.add(child);
                    next.add(child.getId());
                }
            }
            if (children.size() > remaining) {
                log.warn("树遍历达到节点上限 {}，结果已截断: tenantId={}, rootId={}, depth={}",
                        MAX_TOTAL_NODES, tenantId, rootId, depth);
                return new Descendants(found, true);
            }
        }
        level = next;
    }
    return new Descendants(found, false);
}
```

### Go

```go
const (
	maxDepth      = 5
	maxTotalNodes = 5000
)

func collectDescendants(ctx context.Context, db *gorm.DB, tenantID, rootID uint64) (found []Node, truncated bool, err error) {
	visited := map[uint64]struct{}{rootID: {}}
	level := []uint64{rootID}
	for depth := 1; depth <= maxDepth && len(level) > 0; depth++ {
		var next []uint64
		for batch := range slices.Chunk(level, inBatchSize) {
			remaining := maxTotalNodes - len(found)
			var children []Node
			err = db.WithContext(ctx).
				Where("tenant_id = ? AND parent_id IN ?", tenantID, batch).
				Order("id").
				Limit(remaining + 1).
				Find(&children).Error
			if err != nil {
				return nil, false, fmt.Errorf("查询子节点: %w", err)
			}
			for _, c := range children {
				if _, ok := visited[c.ID]; ok || len(found) >= maxTotalNodes {
					continue
				}
				visited[c.ID] = struct{}{}
				found = append(found, c)
				next = append(next, c.ID)
			}
			if len(children) > remaining {
				slog.WarnContext(ctx, "树遍历达到节点上限，结果已截断", "root", rootID, "depth", depth)
				return found, true, nil
			}
		}
		level = next
	}
	return found, false, nil
}
```
