# Go 风格、测试、性能与新特性

项目已有写法优先。以下用于新代码或项目没有约定时。

## 命名

- 包名：小写单词，不用下划线或驼峰，如 `user`、`orderservice`。不用 `common`、`util`、`base` 这类无意义的名字，按职责拆开。
- 不要重复包名：`user.Service` 而不是 `user.UserService`。
- 缩写词大小写一致：`userID`、`HTTPServer`、`parseJSON`，不写 `userId`、`HttpServer`。
- 常量用驼峰：导出 `MaxRetryCount`，私有 `maxRetryCount`。不写 `MAX_RETRY_COUNT`。
- 单方法接口用方法名加 `er`：`Reader`、`Formatter`。多方法接口描述行为：`FileSystem`。
- 作用域越小名字越短：循环里 `i`、`n`，包级变量写全称。
- 接收者用一两个字母，同一类型的所有方法保持一致，不用 `this`、`self`。
- 接口定义在使用方，只含用得到的方法。只有一个实现、又不需要在测试中替换时，不必先建接口。

## 代码组织

import 分三组，组间空行：标准库、第三方、项目内部。

```go
import (
	"context"
	"fmt"

	"github.com/gin-gonic/gin"
	"gorm.io/gorm"

	"example.com/shop/internal/model"
)
```

`goimports` 默认把内部包和第三方放在一组，分开要加 `-local example.com/shop`。

常见目录布局（小项目不必照搬，单个 `main` 包加几个文件就够）：

```
project/
├── cmd/server/main.go
├── internal/
│   ├── handler/
│   ├── service/
│   ├── repository/
│   └── model/
├── api/
├── configs/
├── scripts/
├── go.mod
└── go.sum
```

- `internal/` 由编译器保证外部无法导入，私有代码都放这里。`pkg/` 只放确实给外部用的代码。
- 测试文件与源文件同目录。文件超过约 500 行时按职责拆分（经验值）。
- `main` 只做装配：读配置、建依赖、启动、等待退出。`log.Fatal` 和 `os.Exit` 会跳过所有 `defer`，只在 `main` 里、且没有待执行清理时使用。

## 注释

- 导出的类型、函数、变量写文档注释，以标识符名开头：`// FindByID 按主键查询用户，不存在时返回 ErrUserNotFound。`
- 每个包有一段包注释，放在任意一个文件的 `package` 声明上方。
- 写清返回哪些哨兵错误、是否并发安全、谁负责关闭资源。复述代码的注释不写。

## 错误类型

只需要判断是哪种错误时用哨兵错误，调用方还要读取字段时定义类型：

```go
var ErrUserNotFound = errors.New("user not found")

type ValidationError struct {
	Field   string
	Message string
}

func (e *ValidationError) Error() string {
	return fmt.Sprintf("validation failed on %s: %s", e.Field, e.Message)
}
```

用指针接收者实现 `Error()` 时，创建和匹配都用指针：`errors.As(err, &target)` 的 `target` 类型是 `*ValidationError`。

## 测试

```go
func TestAdd(t *testing.T) {
	tests := []struct {
		name string
		a, b int
		want int
	}{
		{"正数", 1, 2, 3},
		{"负数", -1, -2, -3},
		{"零值", 0, 0, 0},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := Add(tt.a, tt.b); got != tt.want {
				t.Errorf("Add(%d, %d) = %d, want %d", tt.a, tt.b, got, tt.want)
			}
		})
	}
}
```

- 失败信息写成 `函数(输入) = 实际, want 期望`，不看代码也能定位。
- 每条用例的断言逻辑不同，就不要硬塞进一张表，拆成多个测试函数。命名用 `TestFindByID_NotFound` 表达场景。
- `t.Fatal` 只能在测试自己的 goroutine 里调用，其他 goroutine 用 `t.Error`。
- 子测试用 `t.Parallel()` 且 `go` 行低于 1.22 时，必须先 `tt := tt`。

```go
func newTestDB(t *testing.T) *gorm.DB {
	t.Helper()
	db := openTestDB(t.TempDir())
	t.Cleanup(func() { closeDB(db) })
	return db
}
```

基准测试 1.24+ 用 `for b.Loop()`，它会排除准备阶段的耗时，也避免被测代码被优化掉。更早版本用 `for i := 0; i < b.N; i++`，准备代码后调用 `b.ResetTimer()`。

## 性能

先保证正确，再测量，最后只改热点。没有 pprof 或基准数据时不做优化。

| 现象 | 处理 |
|---|---|
| 循环里 `+=` 拼接字符串 | `strings.Builder`，能估算长度就 `Grow` |
| 已知长度的切片反复扩容 | `make([]T, 0, n)`。写成 `make([]T, n)` 再 `append` 会在前面多出 n 个零值 |
| N+1 查询 | 批量查询或预加载，见 query-performance-safety |
| 高频创建临时大对象 | `sync.Pool`，放回前 `Reset`；特别大的 buffer 不要放回，否则内存一直不释放 |
| 锁竞争 | 缩小临界区；读远多于写再考虑 `RWMutex` |
| 每秒百万次级别的热点函数里有 `defer` | 先用基准确认确实是瓶颈，再改成手动调用。1.14 起 `defer` 开销通常可忽略 |
| 无上限并发 | `errgroup.SetLimit` 或信号量，见 `service-patterns.md` |

```bash
# CPU 与内存采样
go test -bench=. -benchmem -cpuprofile=cpu.prof -memprofile=mem.prof ./internal/order
go tool pprof -http=:8081 cpu.prof

# 线上采样，服务需要导入 net/http/pprof
go tool pprof 'http://localhost:6060/debug/pprof/profile?seconds=30'

# 查 goroutine 泄漏：间隔几分钟抓两次，对比同一堆栈的数量
curl -s 'http://localhost:6060/debug/pprof/goroutine?debug=1' | head -50
```

pprof 端口只监听 `127.0.0.1`。`import _ "net/http/pprof"` 会注册到 `http.DefaultServeMux`，对外服务用了默认 mux 就会一并暴露。

## 值得用的新特性

用之前核对 `go.mod` 的 `go` 行。

| 起始版本 | 特性 | 用途 |
|---|---|---|
| 1.20 | `errors.Join`、`context.WithCancelCause` | 汇总错误；记录取消原因 |
| 1.21 | `slices`、`maps`、`cmp`、`min` / `max`、`log/slog` | 替代手写循环、`sort.Slice`、第三方日志库 |
| 1.21 | `context.WithoutCancel`、`WithTimeoutCause`、`sync.OnceValue` | 请求结束后继续工作；超时信息带原因；懒加载 |
| 1.22 | 循环变量每轮独立、`range n`、`ServeMux` 支持 `GET /orders/{id}` | 简单服务可以不用路由库 |
| 1.23 | 迭代器 `iter.Seq`、`slices.Collect`、`maps.Keys` | 注意 `maps.Keys` 返回迭代器且无序，要排序用 `slices.Sorted(maps.Keys(m))` |
| 1.24 | `omitzero`、`b.Loop`、`t.Context()`、`go get -tool`、`os.Root` | `os.Root` 限制文件访问不越出目录，处理用户传入的路径时优先用 |
| 1.25 | `wg.Go`、`testing/synctest`、`http.CrossOriginProtection` | 虚拟时钟测试超时和重试；防 CSRF |
| 1.26 | `new(表达式)`、`errors.AsType[T]`、`go fix` 自动现代化 | `new(0)` 直接得到 `*int`，不再需要 `ptr()` 辅助函数 |
| 1.27 | `encoding/json/v2`、pprof 的 `goroutineleak`、标准库 `uuid` | v1 的 `encoding/json` 继续可用，不需要迁移 |

升级时会暴露的旧 bug：1.21 到 1.24 的编译器可能推迟 nil 检查，`f, err := os.Open(p); name := f.Name(); if err != nil` 能侥幸运行，1.25 起会 panic。`err` 检查必须紧跟调用。

## 依赖与构建

- 提交前 `go mod tidy`，`go.sum` 一起提交。不要手改 `go.sum`。
- 构建脚本里用 `export GOPROXY=...`，不要用 `go env -w`，后者会永久改掉使用者的全局配置。
- 国内访问慢时设 `GOPROXY=https://goproxy.cn,direct` 就够了，它同时代理校验数据库。不要设 `GOSUMDB=off`，那会关闭依赖防篡改校验。私有仓库用 `GOPRIVATE`。
- 发布构建：`CGO_ENABLED=0 go build -trimpath -ldflags="-s -w"`。依赖 cgo 的库（如 `mattn/go-sqlite3`）在 `CGO_ENABLED=0` 时能编译通过，运行时才报错。
