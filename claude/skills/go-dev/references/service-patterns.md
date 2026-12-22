# Go 服务常用模式

按需取用，不必整套照搬。示例的错误信息和超时值按项目调整，超时与连接数都是经验值。

## 并发调用外部服务

```go
func fetchAll(ctx context.Context, ids []int64) ([]*Order, error) {
	orders := make([]*Order, len(ids))
	g, gctx := errgroup.WithContext(ctx)
	g.SetLimit(8)
	for i, id := range ids {
		g.Go(func() error {
			o, err := client.Order(gctx, id)
			if err != nil {
				return fmt.Errorf("order %d: %w", id, err)
			}
			orders[i] = o
			return nil
		})
	}
	if err := g.Wait(); err != nil {
		return nil, err
	}
	return orders, nil
}
```

- `go` 行低于 1.22 时，`g.Go` 前要加 `i, id := i, id`。
- 第一个错误会取消 `gctx`，其余请求随之中断。要求「部分失败也返回成功部分」时，不要返回 error，把错误写进 `errs[i]`，最后 `errors.Join(errs...)`。
- `g.Wait()` 之后 `gctx` 已取消，后面的步骤用 `ctx`。

不引入 errgroup 时用信号量，等待名额也要响应取消：

```go
sem := make(chan struct{}, 8)
var wg sync.WaitGroup
for i, item := range items {
	wg.Add(1)
	go func() {
		defer wg.Done()
		select {
		case sem <- struct{}{}:
			defer func() { <-sem }()
		case <-ctx.Done():
			errs[i] = ctx.Err()
			return
		}
		errs[i] = process(ctx, item)
	}()
}
wg.Wait()
```

items 有几十万条时不要每条开一个 goroutine，改用固定数量的 worker 从 channel 取。

## HTTP 客户端

```go
const maxBody = 8 << 20

type StatusError struct {
	Code int
	Body string
}

func (e *StatusError) Error() string {
	return fmt.Sprintf("上游返回 HTTP %d: %s", e.Code, e.Body)
}

type Client struct {
	base string
	http *http.Client
}

func NewClient(base string) *Client {
	tr := http.DefaultTransport.(*http.Transport).Clone()
	// 默认只有 2，高并发请求同一个上游时连接会反复新建
	tr.MaxIdleConnsPerHost = 32
	return &Client{base: base, http: &http.Client{Timeout: 10 * time.Second, Transport: tr}}
}

func (c *Client) Order(ctx context.Context, id int64) (*Order, error) {
	url := fmt.Sprintf("%s/orders/%d", c.base, id)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, fmt.Errorf("build order request: %w", err)
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return nil, fmt.Errorf("get order %d: %w", id, err)
	}
	defer resp.Body.Close()

	// 多读 1 字节，才能区分「刚好等于上限」和「被截断」
	body, err := io.ReadAll(io.LimitReader(resp.Body, maxBody+1))
	if err != nil {
		return nil, fmt.Errorf("read order %d: %w", id, err)
	}
	if len(body) > maxBody {
		return nil, fmt.Errorf("order %d: response exceeds %d bytes", id, maxBody)
	}
	if resp.StatusCode != http.StatusOK {
		return nil, &StatusError{Code: resp.StatusCode, Body: string(body[:min(len(body), 200)])}
	}
	var o Order
	if err := json.Unmarshal(body, &o); err != nil {
		return nil, fmt.Errorf("decode order %d: %w", id, err)
	}
	return &o, nil
}
```

- 用 `http.DefaultTransport` 的 `Clone()`，不要写 `&http.Transport{}`。后者丢掉代理环境变量、拨号超时和 HTTP/2 设置。
- 1.27 之前，响应体没读完就 `Close`，HTTP/1 连接不会复用。只看状态码时先 `io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))`。
- 请求体要能重试，必须用 `bytes.Reader` / `strings.Reader` 构造，或自己设置 `req.GetBody`。
- `min` 需要 1.21+。

## 后台 worker

```go
var (
	ErrQueueFull    = errors.New("queue full")
	ErrWorkerClosed = errors.New("worker closed")
)

// Worker 串行消费任务，Stop 会先排空队列再返回。
type Worker struct {
	mu     sync.RWMutex
	closed bool
	queue  chan func(context.Context) error
	done   chan struct{}
}

func NewWorker(size int) *Worker {
	w := &Worker{queue: make(chan func(context.Context) error, size), done: make(chan struct{})}
	go w.loop()
	return w
}

func (w *Worker) loop() {
	defer close(w.done)
	for task := range w.queue {
		w.run(task)
	}
}

func (w *Worker) run(task func(context.Context) error) {
	// 不继承请求或信号的 ctx，否则停机时已入队的任务会全部失败
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	defer func() {
		if r := recover(); r != nil {
			slog.Error("任务 panic", "panic", r, "stack", string(debug.Stack()))
		}
	}()
	if err := task(ctx); err != nil {
		slog.Error("任务失败", "err", err)
	}
}

// Push 不阻塞。队列满时返回错误，由调用方决定重试、同步执行还是放弃。
func (w *Worker) Push(task func(context.Context) error) error {
	w.mu.RLock()
	defer w.mu.RUnlock()
	if w.closed {
		return ErrWorkerClosed
	}
	select {
	case w.queue <- task:
		return nil
	default:
		return ErrQueueFull
	}
}

// Stop 可重复调用，ctx 到期时放弃等待。
func (w *Worker) Stop(ctx context.Context) error {
	w.mu.Lock()
	if !w.closed {
		w.closed = true
		close(w.queue)
	}
	w.mu.Unlock()
	select {
	case <-w.done:
		return nil
	case <-ctx.Done():
		return fmt.Errorf("worker drain: %w", ctx.Err())
	}
}
```

- `closed` 加锁是为了避免「向已关闭的 channel 发送」导致 panic。
- 队列满时静默丢弃等于丢数据。不能丢的任务要落库再异步处理，见 async-task-pattern。
- 内存队列在进程崩溃时会丢失，这是它的上限。

## 优雅停机

```go
func Run(addr string, h http.Handler, w *Worker, closeDB func() error) error {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	srv := &http.Server{
		Addr:              addr,
		Handler:           h,
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       120 * time.Second,
	}
	serveErr := make(chan error, 1)
	go func() { serveErr <- srv.ListenAndServe() }()

	var runErr error
	select {
	case runErr = <-serveErr:
	case <-ctx.Done():
		// 恢复默认信号处理，再按一次 Ctrl+C 能强制退出
		stop()
	}

	// ctx 此时已取消，停机必须用新的 context
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	return errors.Join(
		runErr,
		srv.Shutdown(shutdownCtx),
		w.Stop(shutdownCtx),
		closeDB(),
	)
}
```

- 同时监听 `serveErr`，否则端口被占用时进程会一直挂着，看起来像启动成功。
- 停机总时长要小于容器的宽限期（Docker 默认 10 秒，Kubernetes 默认 30 秒），否则会被强杀。用 compose 时把 `stop_grace_period` 调到大于它。
- `Shutdown` 不管 WebSocket（已被劫持的连接），SSE 则会一直占到停机超时。两者都要自己通知退出，如 `srv.RegisterOnShutdown`。

## Gin 陷阱

- 在 handler 里开 goroutine 不能直接用 `c`，它会被放回池子给下一个请求用。先取出需要的值，或用 `c.Copy()`。
- 往下传 ctx 用 `c.Request.Context()`。把 `c` 当 `context.Context` 传时，默认 `c.Done()` 返回 nil，客户端断开后不会取消，除非设置 `engine.ContextWithFallback = true`。
- `binding:"required"` 会拒绝零值：`{"qty":0}`、`{"enabled":false}` 都报错。允许零值的必填字段用指针。
- `c.Bind*` 失败时会自动写 400 并中止，之后再写响应会出现重复写头的警告。要自定义错误格式就用 `c.ShouldBind*`。
- `c.Abort()` 只阻止后面的 handler，当前函数会继续往下走，后面必须 `return`。`c.JSON` 同理。
- 请求体只能读一次。中间件读过后要重新赋值 `c.Request.Body`，或统一用 `c.ShouldBindBodyWith`。
- 生产环境设 `gin.SetMode(gin.ReleaseMode)`，并用 `SetTrustedProxies` 配置真实代理。默认信任所有代理，`c.ClientIP()` 能被请求头伪造。
