---
name: go-dev
description: Go 开发规范与踩坑清单，覆盖错误处理、context、goroutine 泄漏、HTTP 客户端与停机、Gin、GORM、SQLite 并发写、测试与工具链。编写、修改、审查 .go 或 go.mod 时使用。
paths:
  - "**/*.go"
  - "**/go.mod"
  - "**/go.sum"
---

# Go 开发规范

项目自身规范优先于本技能。动手前先看 `go.mod` 的 `go` 版本、已用的框架（Gin / 标准库、GORM / sqlc / pgx）和现有写法，不要顺手换库。

| 需要时再读 | 内容 |
|---|---|
| `references/go-style.md` | 命名、注释、目录结构、测试写法、性能与 pprof、各版本新特性 |
| `references/service-patterns.md` | 可直接套用的完整代码：HTTP 客户端、后台 worker、优雅停机、并发限流；Gin 陷阱 |
| `references/gorm-sqlite.md` | 用到 GORM 或 SQLite 时必读：零值更新、条件链、事务、软删除、WAL 与锁 |

日期加减、前后 N 个月、账期计算见 time-zone-safety。这里只记一条：`AddDate(0, 1, 0)` 遇到月末会溢出，1 月 31 日加一个月得到 3 月 3 日（平年），不是 2 月 28 日。

## 检查命令

```bash
goimports -w <改动的文件>
go vet ./...
golangci-lint run
go test -race ./...
```

- `go test` 只跑 vet 的一小部分检查，不含 `copylocks`、`lostcancel`。`go vet` 要单独执行。
- `-race` 依赖 cgo。CI 镜像没有 gcc 或设置了 `CGO_ENABLED=0` 时会直接报错，不要因此去掉 `-race`，应换镜像或单独开一步。`-race` 只能发现实际执行到的竞争，并发代码要有并发的测试。
- golangci-lint v2 的配置必须有 `version: "2"`，v1 配置用 `golangci-lint migrate` 转换。默认规则之外值得开的：`errorlint`、`bodyclose`、`noctx`、`nilerr`、`sqlclosecheck`、`rowserrcheck`、`modernize`（v2.6+）。
- 只格式化改动的文件，避免无关 diff。

## 版本决定语义

语言行为由 `go.mod` 的 `go` 行决定，不是由本机工具链决定。写代码前先确认：

| `go` 行 | 影响 |
|---|---|
| < 1.22 | `for` 循环变量全程共用一个。闭包、goroutine、取地址都要先 `x := x`，否则全部拿到最后一个值 |
| ≥ 1.22 | 每轮一个新变量，`x := x` 是多余代码；可用 `for i := range n` |
| < 1.23 | 循环里的 `time.After` 到期前不会被回收，要用 `time.NewTimer` + `Stop` |
| ≥ 1.25 | 可用 `wg.Go`、`testing/synctest`；`GOMAXPROCS` 自动识别容器 CPU 限额，更早版本要用环境变量设置 |

- 用新 API 前核对起始版本，不要为了一个语法糖抬高 `go` 行。常用新特性清单在 `references/go-style.md`。
- Go 1.26 起 `go fix ./...` 能自动改成新写法。先看 `go fix -diff ./...`，并且单独提交，不要混进功能改动。

## 错误处理

- 加上下文用 `%w`。用 `%v` 会切断错误链，上层 `errors.Is` / `errors.As` 全部失效。只有刻意不想让调用方依赖底层错误时才用 `%v`。
- 判断错误用 `errors.Is` / `errors.As`（1.26+ 可用 `errors.AsType[T]`），不要用 `==`、类型断言或匹配错误文本。`os.IsNotExist(err)` 不会解包，要写 `errors.Is(err, fs.ErrNotExist)`。
- **一个错误只处理一次**：要么返回，要么记录日志。中间层「记一条日志再 return」会让同一个错误打印好几遍。只在最外层（HTTP 中间件、goroutine 入口、main）记录。
- 不写 `result, _ := doSomething()`。确实可以忽略时，在上一行注释说明原因。
- 写文件时 `Close` 的错误不能丢，磁盘满往往在这时才报。重要文件先写同目录临时文件，再 `Sync`、`Close`、`Rename`，避免崩溃后留下半截文件。
- 对外返回的错误要脱敏：`*url.Error` 的文本包含完整 URL，查询参数里的 token 会跟着泄漏到响应和日志。
- 批量操作用 `errors.Join` 汇总失败项，同时返回成功的部分，不要第一个失败就丢掉全部结果。

**nil 接口陷阱**：返回类型是 `error` 时，不要返回具体类型的 nil 指针变量，调用方的 `err != nil` 会成立。

```go
// 错误：校验通过时也返回了非 nil 的 error
func validate(o Order) error {
	var e *ValidationError
	if o.Qty <= 0 {
		e = &ValidationError{Field: "qty"}
	}
	return e
}
```

正确做法：失败时直接 `return &ValidationError{...}`，成功时写字面量 `return nil`。

## context

- 作为第一个参数传到底。中途换成 `context.Background()` 等于丢掉取消、超时和链路追踪。不要存进 struct。
- `WithTimeout` / `WithCancel` 后立刻 `defer cancel()`。循环里要把循环体抽成函数，否则 `defer` 攒到最后才执行。
- 请求返回后还要继续的工作（写审计、发通知）不能用请求的 ctx，handler 一返回它就被取消。用 `context.WithoutCancel(ctx)`（1.21+）保留 value，再套一个新的超时。
- `select` 等待 `ctx.Done()` 只是让**等待方**提前返回，里面的工作并没有停：

```go
// 错误：ctx 取消后 process 返回了，但 doWork 还在跑
go func() { done <- doWork() }()

// 正确：把 ctx 传进去，由 doWork 自己响应取消
go func() { done <- doWork(ctx) }()
```

- `time.Sleep` 不响应取消。重试间隔用 `select` 同时等 timer 和 `ctx.Done()`。

## goroutine 与并发

启动前必须能回答三个问题：谁等它结束？怎么让它停？panic 了怎么办？

- **泄漏**：最常见的是接收方提前返回，发送方永远卡在无缓冲 channel 上。结果 channel 给足缓冲（`make(chan T, 1)`），或发送时 `select` 上 `ctx.Done()`。
- **panic**：任何 goroutine 里未恢复的 panic 都会让整个进程退出，Gin 的 `Recovery` 管不到你自己开的 goroutine。长期运行的后台 goroutine 要在入口 `recover` 并记录堆栈。
- **并发调用且要处理错误**：用 `errgroup.WithContext` + `SetLimit`。注意 `Wait` 返回后派生的 ctx 已被取消，后续步骤要用原来的 ctx。
- **限流**：对外部服务和数据库的并发必须有上限。`SetLimit` 或带缓冲的 channel 都行，获取名额时要同时响应 `ctx.Done()`。
- **收集结果**：预分配 `results := make([]T, len(items))`，每个 goroutine 只写自己的下标，不需要锁。并发 `append` 或写 map 必须加锁。
- **`wg.Add(1)` 写在 `go` 语句之前**，写在 goroutine 里面会让 `Wait` 提前返回。
- **map** 并发读写会触发 `fatal error`，`recover` 也拦不住。默认用 `sync.RWMutex` + map；`sync.Map` 只适合 key 基本不变、读远多于写的场景。
- **不要拷贝锁**：含 `sync.Mutex`、`sync.WaitGroup` 的 struct，方法用指针接收者，不要按值传参或放进 `range` 的值变量。
- 持锁期间不要做网络或磁盘 IO。把要写的数据拷贝出来，解锁后再写。
- channel 用来传递数据所有权和通知；只是保护一个字段时，`Mutex` 或 `atomic.Int64` 更简单。
- channel 只由发送方关闭。多个发送方时不要直接关数据 channel，用单独的 `done` channel 或 ctx 通知。

## 切片、defer、JSON

- `append(a[:2], x)` 会改写 `a[2]`，因为底层数组是同一个。要独立结果用 `slices.Clone`，或用 `a[:2:2]` 限制容量。从大切片里长期保留一小段也要 clone，否则整块内存无法释放。
- `for _, v := range items { v.X = 1 }` 改的是副本，要用 `items[i].X = 1`。
- `defer` 在函数返回时执行，不是循环结束时。循环里打开文件或连接要抽成函数。
- `defer` 的参数在声明时就求值：`defer log.Println(time.Since(start))` 永远接近 0，要包一层 `defer func() { ... }()`。
- JSON 区分「没传」和「传了零值」要用指针字段。`omitempty` 会丢掉合法的 `0`、`false`、`""`，对外接口慎用。
- `omitempty` 对 `time.Time` 等 struct 无效，会输出 `0001-01-01T00:00:00Z`。1.24+ 用 `omitzero`，更早版本用 `*time.Time`。两者对切片也不同：空切片 `[]int{}` 会被 `omitempty` 省略，`omitzero` 则输出 `[]`。
- nil 切片序列化为 `null`，前端遍历会报错。返回列表前保证是 `[]T{}`。
- 数字解到 `any` 会变成 `float64`，超过 2^53 的 ID 会丢精度。用具体类型，或 `Decoder.UseNumber()`。
- `len(s)` 是字节数，`s[:n]` 会把中文切成乱码。按字符截断先转 `[]rune`。

## HTTP

- `http.Get` 和 `http.DefaultClient` **没有超时**。自建 `http.Client` 并复用，每次请求新建 `Transport` 会耗尽连接。
- `Client.Timeout` 包含读响应体的时间，下载大文件会被中途切断。这类请求改用 ctx 控制，加 `Transport.ResponseHeaderTimeout`。
- `err == nil` 后立刻 `defer resp.Body.Close()`。4xx / 5xx 不算 `err`，必须检查状态码。
- 读响应体要有上限：`io.LimitReader(body, max+1)`，读完判断是否超限。只写 `max` 会把截断的数据当成完整数据。
- 只重试幂等请求的网络错误、429、5xx；遵守 `Retry-After`；4xx 重试没有意义。
- 服务端必须设 `ReadHeaderTimeout`，请求体用 `http.MaxBytesReader` 限制。`WriteTimeout` 会切断 SSE、流式导出和长轮询，有这类接口时不要全局设置。
- 停机顺序：停止接收请求 → 等在途请求 → 停后台 worker 并排空队列 → 关数据库。停机用的 ctx 要新建，信号的 ctx 此时已经取消。`ListenAndServe` 正常停机返回 `http.ErrServerClosed`，不是故障。

## 数据库要点

详细说明和示例在 `references/gorm-sqlite.md`，最容易出事的几条：

- GORM `Updates(struct)` 会忽略零值字段，要更新成 0 / false / "" 必须用 map 或 `Select`。
- `First` 查不到返回 `ErrRecordNotFound`；`Find` 查不到不报错，要看 `RowsAffected`。
- 事务回调里只能用 `tx`，用了外层 `db` 就不在事务里，连接池只有 1 个连接时还会死锁。
- 循环里逐条查询是 N+1，改用 `Preload` 或 `IN` 批量查询，见 query-performance-safety。
- Raw SQL 的别名避开保留字：MySQL 的 `order`、`rank`（8.0+）、`year_month`、`groups`（8.0+）。
- `database/sql` 查询后 `defer rows.Close()`，循环结束检查 `rows.Err()`，漏掉会把中途断开当成查完了。

## 测试

- 表驱动 + `t.Run`；辅助函数加 `t.Helper()`，资源用 `t.Cleanup()` 释放，目录用 `t.TempDir()`。
- 不要用 `time.Sleep` 等异步结果。1.25+ 用 `testing/synctest`，更早版本用 channel 同步。
- 用了 `t.Setenv` 或 `t.Chdir` 就不能 `t.Parallel()`，会 panic。
- 访问外网或真实数据库的测试默认 `t.Skip`，用环境变量显式开启。
