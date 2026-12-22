# GORM 与 SQLite

行为以 GORM v2（`gorm.io/gorm`）为准。项目用 sqlc、pgx 或 `database/sql` 时只看事务和 SQLite 部分。

## 零值

| 写法 | 实际行为 | 正确做法 |
|---|---|---|
| `Updates(User{Age: 0})` | 忽略零值字段，`RowsAffected` 仍为 1，看不出异常 | `Updates(map[string]any{"age": 0})` 或 `Select("age").Updates(...)` |
| `Where(&User{Age: 0}).Find(&list)` | 零值不参与条件，返回全表 | `Where("age = ?", 0)` 或 map |
| 字段带 `default:true`，创建时传 `false` | 被当成没传，写入 `true` | 字段用 `*bool`，或去掉 tag 由代码赋值 |
| `Save(&u)` | 更新**所有**字段，主键不存在时变成插入 | 部分更新一律用 `Updates`，`Save` 只用于刚完整查出来的对象 |

`map` 更新接收用户输入时，必须按白名单挑字段，否则调用方能改任意列。

## 查询

- `First` / `Take` / `Last` 查不到返回 `gorm.ErrRecordNotFound`，用 `errors.Is` 判断。「不存在」要和「查询失败」分开处理，不要一律返回 404。
- `Find` 查不到不返回错误。查单条又不想触发 not found 日志时：`r := db.Limit(1).Find(&u, id)`，再看 `r.RowsAffected`。
- **复用目标变量**：`u` 里已有主键时，`db.First(&u, "name = ?", x)` 会额外带上 `id = 旧值`，结果查不到。每次查询用新变量，循环里尤其注意。
- `db.First(&u, idStr)` 中字符串会被当成 SQL 片段拼进去，`"1 OR 1=1"` 直接注入。字符串参数一律写 `db.First(&u, "id = ?", idStr)`。
- `Order(...)`、`Select(...)`、`Group(...)` 传字符串时不转义。排序字段来自前端时用白名单映射，不要直接拼。
- `Where("a = ?").Or("b = ?")` 与前面的条件是平级 OR，会冲掉租户等过滤条件。要分组写成一个 `Where("a = ? OR b = ?", x, y)`，GORM 会自动加括号。
- 检查 `.Error` 要放在链条末尾：`if err := db.Where(...).Find(&list).Error; err != nil`。

## 条件链污染

`db.Where(...)` 返回的 `*gorm.DB` 不能当模板重复用，条件会累加：

```go
q := db.Model(&User{}).Where("age >= ?", 18)
// 第二条实际是 age >= 18 AND name = 'a' AND name = 'b'，结果永远是 0
q.Where("name = ?", "a").Count(&n1)
q.Where("name = ?", "b").Count(&n2)

// 正确：Session 之后每次都从同一份条件开始
q = db.Model(&User{}).Where("age >= ?", 18).Session(&gorm.Session{})
```

- 分页时先 `Count`，再接 `Order().Limit().Offset().Find()`，可以共用同一个 `q`。反过来先加 `Limit` / `Offset` 再 `Count`，总数会错，第二页起通常变成 0。
- 泛型 API（v1.30+）`gorm.G[User](db).Where(...)` 没有这个问题，且强制传 ctx。新项目可以直接用，老项目不要混用两套。

## 事务

```go
err := db.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
	if err := tx.Create(&order).Error; err != nil {
		return err
	}
	r := tx.Model(&Stock{}).
		Where("sku = ? AND qty >= ?", order.SKU, order.Qty).
		Update("qty", gorm.Expr("qty - ?", order.Qty))
	if r.Error != nil {
		return r.Error
	}
	if r.RowsAffected == 0 {
		return ErrOutOfStock
	}
	return nil
})
```

- 回调里全部用 `tx`。误用外层 `db` 时，这条语句不受回滚保护；连接池只有 1 个连接（SQLite 常见）时会互相等待，一直卡到 ctx 超时。调用其他 repository 方法时把 `tx` 传进去。
- 只有返回 error 才回滚。`tx.Create(...)` 的错误没检查，回调返回 nil，事务照样提交前面成功的部分。
- 扣库存、改状态用「条件更新 + 检查 `RowsAffected`」，不要先查再改。
- 事务里不发 HTTP 请求、不推消息。提交后再做，否则锁持有时间不可控，回滚后消息也收不回来。
- MySQL 的 `RowsAffected` 默认是「实际变化的行数」，更新成相同的值返回 0。要按匹配行数判断，DSN 加 `clientFoundRows=true`。

## 软删除

模型有 `gorm.DeletedAt` 时：

- 唯一索引仍包含已删除的行，删除后重建同名数据会冲突。PostgreSQL 和 SQLite 用部分索引 `WHERE deleted_at IS NULL`；MySQL 不支持部分索引，改用 `gorm.io/plugin/soft_delete` 的整数标记，与业务字段组成联合唯一索引。
- `db.Table("users")`、`Raw`、手写 `Joins("JOIN users ...")` 都**不会**自动过滤已删除的行，要自己加条件。
- 物理删除用 `Unscoped().Delete(...)`，确认是业务需要再写。

## 关联

- `Preload("Orders")` 用第二条 `IN` 查询加载，不会 N+1。主查询结果很大时 `IN` 列表也会很长，先分页。
- `Preload("Orders", "status = ?", "paid")` 只过滤子表，不过滤主表。要按子表条件筛主表用 `Joins` 或 `EXISTS`。
- 关联名写错返回 `unsupported relations`，不检查 `.Error` 就会得到空数据。
- `Create` / `Save` 默认会级联写入关联：新的子对象会被插入，已存在的子对象不会被更新。不需要时用 `Omit(clause.Associations)`。

## 其他

- `Update` / `Delete` 没有条件时返回 `ErrMissingWhereClause`，这是保护。不要为了消除报错打开 `AllowGlobalUpdate`。
- 判断唯一键冲突：`gorm.Config{TranslateError: true}` 后用 `errors.Is(err, gorm.ErrDuplicatedKey)`。不开这个选项永远是 false。
- `FirstOrCreate` 不是原子操作，并发下会重复插入或报唯一键冲突。用唯一索引 + `clause.OnConflict`。
- 批量插入用 `CreateInBatches(&list, 500)`，避免超过数据库的占位符上限（PostgreSQL 65535 个）。
- `UpdateColumn(s)` 跳过 hook 和 `updated_at`。
- 连接池默认不限制打开数、空闲只留 2 个。通过 `db.DB()` 设置 `SetMaxOpenConns`、`SetMaxIdleConns`、`SetConnMaxLifetime`，最后一个要小于数据库或代理的空闲断开时间，否则偶发 `bad connection`。
- `AutoMigrate` 不删列、不处理数据迁移，生产环境用迁移工具。

## SQLite 并发写

同一时刻只有一个写事务。出现 `database is locked` 按顺序处理：

1. **开 WAL**：读不阻塞写，写不阻塞读。
2. **设 `busy_timeout`**：等锁而不是立即失败。
3. **先读后写的事务用 `BEGIN IMMEDIATE`**：默认的延迟事务先拿读锁，写时再升级。期间有别人提交过，就立刻返回 `SQLITE_BUSY`（扩展码 517），`busy_timeout` 对它无效。实测 16 个 goroutine 并发「读出来加一再写回」，延迟事务失败率约九成，改成 immediate 后为 0。
4. 写入很频繁时，单独建一个 `SetMaxOpenConns(1)` 的写连接池，读走另一个池。

参数写在 DSN 里，两种驱动的写法不同，**写错不会报错，只是不生效**：

```go
// 纯 Go 驱动 github.com/glebarez/sqlite（modernc），不需要 cgo
dsn := "file:app.db?_pragma=journal_mode(WAL)&_pragma=busy_timeout(5000)&_pragma=foreign_keys(1)&_txlock=immediate"

// cgo 驱动 gorm.io/driver/sqlite（mattn）
dsn := "file:app.db?_journal_mode=WAL&_busy_timeout=5000&_foreign_keys=1&_txlock=immediate"
```

- 启动后执行一次 `PRAGMA journal_mode`、`PRAGMA foreign_keys` 确认真的生效。
- 不要用 `db.Exec("PRAGMA busy_timeout=...")`，它只作用于连接池里的某一个连接，其他连接仍是默认值。`journal_mode=WAL` 例外，它写进数据库文件。
- **外键默认不检查**，每个连接都要打开。
- `:memory:` 每个连接是一个独立的空库，表现为偶发 `no such table`。测试用 `t.TempDir()` 下的文件，或 `SetMaxOpenConns(1)`。
- WAL 依赖共享内存，数据库文件不能放在 NFS、SMB 或 WSL 的 `/mnt/c` 上。
- WAL 模式下直接复制 `.db` 文件会丢掉 `-wal` 里的数据。备份用 `VACUUM INTO 'backup.db'`。
- 事务要短。长时间不结束的读事务会让 `-wal` 文件一直增长。
