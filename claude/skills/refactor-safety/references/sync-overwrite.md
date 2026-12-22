# 外部数据同步：不覆盖人工修改

SKILL.md 第 9 节的实现。适用于从 ERP、CRM、开放平台等定时或手动同步，且目标字段允许用户在本系统修改的场景。

## 表结构

在映射表（外部 ID 与本地 ID 的对应关系）里，为每个用户可改的同步字段加一列「上次同步写入的值」，如 `last_category_id`。不要放进业务表，它只属于同步逻辑。

## 判断逻辑

```java
/** 返回是否写入。源端缺失不动；当前值已被人工修改也不动。 */
boolean syncCategory(Product product, ProductMapping mapping, Long sourceValue) {
    if (sourceValue == null) {
        return false;
    }
    Long current = product.getCategoryId();
    Long last = mapping.getLastCategoryId();
    if (!Objects.equals(current, last)) {
        log.info("跳过覆盖，已被人工修改: productId={}, current={}, last={}, source={}",
                product.getId(), current, last, sourceValue);
        return false;
    }
    product.setCategoryId(sourceValue);
    mapping.setLastCategoryId(sourceValue);
    return true;
}
```

- 首次同步时 `current` 和 `last` 都为空，相等，正常写入。
- 用户主动清空（`current` 为空而 `last` 有值）也算人工修改，不再填回去。
- 只在真正写入时更新 `last`，两者在同一个事务里保存。

## 容易漏的情况

- **老数据**：功能上线时已有数据的 `last` 全是空的，会被全部判定为「人工修改」而不再同步。上线脚本里要先决定：信任现有值就把 `last` 回填成当前值；分不清哪些被改过，就让业务确认。
- **「没返回」和「明确清空」**：接口能区分这两种（字段不存在与字段为 `null`）时分开处理；不能区分时按缺失处理，不清空。
- **并发**：读出来判断、再保存，期间用户可能刚好修改。用带条件的更新，影响行数为 0 就跳过：

```sql
-- PostgreSQL。MySQL 把 IS NOT DISTINCT FROM 换成 <=>
UPDATE product
SET category_id = #{sourceValue}
WHERE id = #{id} AND category_id IS NOT DISTINCT FROM #{last}
```

- **MyBatis-Plus / JPA 的空值更新策略不同**：前者的 `updateById` 默认跳过 `null` 字段，后者的 `save` 会把 `null` 写进去。同一段同步代码在两种框架里结果不同，要实测。
- **全量同步的删除**：源端少返回的数据不等于已删除。先校验返回数量（例如比上次少一半以上就中止并告警，经验值），再做标记删除，不直接物理删除。

## 测试

至少覆盖：首次同步、源端变化且用户未改、用户改过、用户清空、源端缺失、同一数据重复同步两次结果不变。
