---
name: python-dev
description: Python 开发规范与踩坑清单，覆盖 uv 依赖管理、类型注解、异常、日志、HTTP 超时重试、asyncio、subprocess、编码、pytest 与 ruff。编写、修改、审查 .py 或 pyproject.toml 时使用。
paths:
  - "**/*.py"
  - "**/pyproject.toml"
  - "**/requirements*.txt"
  - "**/setup.py"
  - "**/Pipfile"
---

# Python 开发规范

面向 Python 3.10+。项目自身规范优先于本技能。动手前先看 `requires-python`、`.python-version` 和锁文件，确认版本下限与依赖工具，再决定能用哪些语法。

完整示例在 `references/python-examples.md`：带重试的 HTTP 客户端、限流并发、命令行脚本骨架、pytest 写法、`pyproject.toml` 模板。要写这几类代码时先读。

## 依赖管理

先认出项目在用什么，**跟随它，不要混用**：

| 看到的文件 | 用什么 |
|---|---|
| `uv.lock` | `uv add` / `uv sync` / `uv run` |
| `poetry.lock` | `poetry add` / `poetry install` |
| `Pipfile.lock` | `pipenv` |
| 只有 `requirements*.txt` | `pip`，改依赖时同步更新文件；有 `requirements.in` 说明用 pip-tools，改 `.in` 再重新编译 |
| 都没有（新项目） | uv |

uv 要点：

```bash
# 新增运行依赖与开发依赖，会同时更新 pyproject.toml 和 uv.lock
uv add httpx
uv add --dev pytest ruff

# 运行前自动同步环境，不需要 activate
uv run pytest

# CI 与镜像构建：锁文件过期时直接报错
uv sync --locked --no-dev
```

- 不要用 `uv pip install` 给项目加依赖。它不写 `pyproject.toml`，下次 `uv sync` 就会被删掉。
- `--locked` 会检查锁文件是否与 `pyproject.toml` 一致，`--frozen` 不检查。CI 用 `--locked`，否则会悄悄装旧依赖。
- `uv.lock` 要提交，`.venv` 不提交。应用锁定版本；要发布的库在 `dependencies` 里只写下限，不写死版本。
- 通过镜像源解析时，`uv.lock` 会记录镜像地址。团队共用的仓库要统一源，否则锁文件反复变动。
- 单文件脚本用内联依赖声明（文件头 `# /// script`），`uv run x.py` 自动准备环境，不必建项目。
- 不要向系统 Python 装包。Debian / Ubuntu / Homebrew 会报 `externally-managed-environment`，不要用 `--break-system-packages` 绕过，改用虚拟环境，命令行工具用 `uvx` 或 `pipx`。

## 检查工具

- 新项目：`ruff check` + `ruff format` 替代 black、isort、flake8；类型检查用 mypy 或 pyright，选一个。
- 已有 black / isort / flake8 配置的项目继续用原来的，不要顺手换，会产生大量格式 diff。
- ruff 默认启用的规则在不同版本之间差别很大，要在 `pyproject.toml` 里显式写 `select`。建议至少有 `E F I UP B ASYNC`：`B` 能查出可变默认参数和闭包陷阱，`ASYNC` 能查出协程里的阻塞调用。

## 类型注解

- 用内置泛型和 `|`：`list[str]`、`dict[str, int]`、`User | None`。不再从 `typing` 导入 `List`、`Dict`、`Optional`、`Union`。3.9 及以下的老项目保持 `Optional[...]` 写法。
- 参数类型放宽，返回类型收窄：参数用 `collections.abc` 的 `Iterable` / `Mapping` / `Sequence`，返回具体的 `list` / `dict`。注意 `str` 也是 `Sequence[str]`，误传单个字符串不会报错。
- 返回 `X | None` 的函数，调用方必须先判空。判断用 `is None`，不要用 `if not x`，后者会把 `0`、`""`、空列表一起当成没有。
- 注解在运行时**不校验**。外部数据（请求体、配置、接口响应）要显式校验。
- 版本下限：`Self`、`StrEnum`、`tomllib`、`TaskGroup`、`asyncio.timeout`、`except*` 需要 3.11；`type X = ...` 和 `def f[T](x: T)` 需要 3.12。

**dataclass 还是 pydantic**：

| 场景 | 选择 |
|---|---|
| 程序内部传值，数据由自己构造 | `@dataclass(slots=True)`，不可变加 `frozen=True` |
| 数据来自外部，需要校验、转换、报错 | pydantic `BaseModel` |
| 只给现成的 dict 标注结构 | `TypedDict` |

pydantic v2 默认会忽略未知字段、把 `"1"` 转成 `1`，且赋值时不再校验。配置文件拼错字段名会静默失效，这类模型设 `extra="forbid"`。v1 与 v2 的方法名不同（`dict()` / `model_dump()`），先看项目版本。

## 容易写错的基础点

- **可变默认参数**：`def f(items=[])` 的列表在所有调用间共享，改用 `items=None` 再新建。dataclass 用 `field(default_factory=list)`。
- **默认值只求值一次**：`def f(now=datetime.now())` 和 dataclass 里的 `created: float = time.time()` 永远是导入时刻。
- **`dict.fromkeys(keys, [])`** 和 `[[]] * n` 里的列表是同一个对象，用推导式。
- **闭包捕获变量而不是值**：循环里的 `lambda: i` 全部得到最后一个 `i`，写成 `lambda i=i: i`。
- 遍历时不要增删同一个 list 或 dict，先收集再处理，或遍历 `list(d)`。
- `zip` 长度不等时静默截断，应当等长就写 `zip(a, b, strict=True)`。
- 金额用 `Decimal("0.1")`，不要用 `float`，也不要 `Decimal(0.1)`。
- `assert` 会被 `python -O` 去掉，不能用来校验输入或权限。
- 时间一律带时区：`datetime.now(timezone.utc)`，见 time-zone-safety。计算耗时用 `time.monotonic()`。

## 异常处理

- 捕获具体异常，`try` 只包住会抛该异常的那一两行。裸 `except:` 连 `KeyboardInterrupt` 和协程取消都会吞掉，禁止使用。
- `except Exception` 只放在最外层边界：批处理的单项、任务循环、请求入口。必须 `logger.exception(...)` 记录堆栈，不能 `pass`。
- 转换异常写 `raise ServiceError(...) from exc`，保留原始原因。只有确实要隐藏内部细节时才用 `from None`。
- 原样上抛用 `raise`，不要 `raise exc`。
- `finally` 里不要 `return`，会吞掉正在传播的异常。清理动作自身可能失败时单独 `try`，避免盖住真正的错误。
- 自定义异常：一个项目一个基类，子类带上调用方需要的字段（如 `user_id`、`code`），不要让调用方解析错误文本。
- 文件、连接、锁一律用 `with`。

## 日志

- 模块级 `logger = logging.getLogger(__name__)`。只有程序入口调用 `basicConfig` 或加 handler，库代码不要配置日志。
- 用参数占位：`logger.info("订单 %s 完成", order_id)`。f-string 在日志级别关闭时也会求值，还会让错误聚合平台把同类日志当成不同的事件。
- 记录异常用 `logger.exception("处理订单 %s 失败", order_id)`，等价于 `error(..., exc_info=True)`。只写 `%s` 加 `exc` 会丢堆栈，而且很多超时异常的文本是空的，至少用 `%r`。
- 打开 DEBUG 时只放开自己的 logger。root 设成 DEBUG 会让 `httpx`、`urllib3` 刷屏，还可能打出请求头里的凭据。
- 不记录 token、密码、完整 Cookie 和请求头。

## HTTP 请求

- **`requests` 默认没有超时**，对方不响应就永远卡住。每次都传 `timeout=(3.05, 30)`（连接、读取，经验值）。`httpx` 默认 5 秒，大响应要调高。
- 两者的读超时都是「两次收到数据的间隔」，不是总时长。要限制总时长得在外层控制，如 `asyncio.timeout`。
- 必须检查状态码：`resp.raise_for_status()`。先检查再 `.json()`，否则拿到 HTML 错误页时会报难懂的解析错误。
- 复用 `requests.Session` / `httpx.Client`，不要每次请求新建。异步的 `httpx.AsyncClient`、`aiohttp.ClientSession` 同理，整个应用共用一个，退出时关闭。
- `httpx` 默认**不跟随重定向**，与 `requests` 相反。
- 只重试幂等请求的网络错误和 429 / 502 / 503 / 504，间隔加随机抖动并遵守 `Retry-After`。`httpx.HTTPTransport(retries=n)` 只重试建立连接失败，不管状态码。
- 不要用 `verify=False` 绕过证书错误。自签证书把 CA 文件传给 `verify`。
- 大文件用流式下载，边读边写，不要 `resp.content` 一次读入内存。

## asyncio

- **协程里不能有阻塞调用**：`requests`、`time.sleep`、同步数据库驱动、大文件读写、CPU 计算会卡住整个事件循环，所有请求一起变慢。用异步库，或 `await asyncio.to_thread(fn, ...)`。CPU 密集用进程池。
- **`create_task` 的返回值要保存**。事件循环只持有弱引用，没人引用的任务可能运行到一半被回收，异常也没人看到。放进集合并 `task.add_done_callback(tasks.discard)`，或用 `TaskGroup`。
- 漏写 `await` 只会得到一个 `never awaited` 警告，代码不执行。
- **`gather` 一个失败时，其余任务不会取消**，会继续在后台跑。要「一个失败全部取消」用 `TaskGroup`（3.11+，抛出的是 `ExceptionGroup`，用 `except*` 接）；要「部分失败也拿到其余结果」用 `return_exceptions=True`，并且逐个检查结果里的异常。
- **并发要限流**：一次性 `gather` 几千个请求会打垮对方或耗尽连接，用 `Semaphore`。
- `CancelledError` 继承自 `BaseException`。捕获它做清理后必须重新 `raise`，否则取消和超时都会失效。
- 超时用 `asyncio.timeout()`（3.11+）或 `asyncio.wait_for()`。3.10 里要捕获 `asyncio.TimeoutError`，3.11 起它才等同于内置 `TimeoutError`。
- 超时取消不了 `to_thread` 里已经在跑的线程，线程会继续执行到结束，进程退出也要等它。阻塞函数自身必须有超时。
- 每个程序只在入口调用一次 `asyncio.run()`，不要在库函数里调用。

## subprocess

- 传列表，不用 `shell=True`。拼接用户输入等于命令注入。确实需要管道时，用两个 `Popen` 连接，或对每个变量 `shlex.quote`。
- `subprocess.run([...], check=True, capture_output=True, text=True, timeout=60)`。不写 `check=True` 时失败不会报错。
- `CalledProcessError` 的文本不含 stderr，记录日志时要自己带上 `exc.stderr`。
- 超时只杀直接子进程。通过 shell 启动的孙进程会残留，需要 `start_new_session=True` 再 `os.killpg`。
- 用 `Popen` 接了 `PIPE` 就要用 `communicate()`，只 `wait()` 会在管道缓冲写满后死锁。
- 参数可能以 `-` 开头时，在前面加 `--`。

## 路径、文件与编码

- `open`、`read_text`、`write_text` **都要写 `encoding="utf-8"`**。3.14 及更早版本的默认编码跟随系统，Windows 中文环境是 GBK，换台机器就乱码。
- 读 Excel 导出的 CSV 用 `utf-8-sig`，否则第一个列名前会多出 `\ufeff`。写给 Excel 打开的 CSV 也用它，并且 `open(..., newline="")`。
- 用 `pathlib`。程序自带的文件基于 `Path(__file__).resolve().parent` 定位，不要依赖当前目录，cron 和 systemd 启动时目录不同。
- 拼接外部传入的文件名时，先 `resolve()` 再用 `is_relative_to(base)` 检查，防止 `../` 越界。`base / "/etc/passwd"` 的结果是 `/etc/passwd`。
- 覆盖重要文件先写同目录临时文件，再 `os.replace`。
- 不要对不可信数据用 `pickle`、`eval`、`yaml.load`，YAML 用 `yaml.safe_load`。

## 性能

先测量再优化，用 `python -X importtime`、`cProfile` 或 `py-spy` 找热点。

- 大文件逐行迭代或用生成器，不要 `readlines()` 或一次性 `list()`。
- 循环拼接字符串用 `"".join(parts)`；反复判断是否存在用 `set` / `dict`。
- 大量网络 IO 用 asyncio 或线程池，CPU 密集用 `ProcessPoolExecutor`。普通线程受 GIL 限制，对纯 Python 计算没有加速。
- 线程池 `submit` 之后不取 `future.result()`，异常会静默丢失。

## 测试

- pytest + 函数式测试 + `parametrize`，按「准备、执行、断言」分段。失败路径必须有用例，用 `pytest.raises(XxxError, match=...)`。
- patch 的是**使用处**的名字：`orders.service` 里 `from x import get`，就要 patch `orders.service.get`。
- 用 `create_autospec` 或 `Mock(spec=...)`。裸 `Mock()` 对任何方法名和参数都返回成功，接口改名后测试照样通过。
- 文件用 `tmp_path`，环境变量用 `monkeypatch`，日志用 `caplog`。测试之间不共享可变状态。
- 异步测试需要 `pytest-asyncio` 或 `anyio`。没装插件时协程测试不会真正执行：pytest 8.4 起直接失败，更早版本只是跳过并告警，容易误以为通过。
