# Python 示例

均按 Python 3.10 语法编写，3.10 与 3.13 上都能运行。超时、重试次数、并发数是经验值，按项目调整。

## 带重试的 HTTP 客户端

```python
from __future__ import annotations

import logging
import random
import time
from email.utils import parsedate_to_datetime
from typing import Any

import httpx

logger = logging.getLogger(__name__)

RETRY_STATUS = {429, 502, 503, 504}


def retry_after(resp: httpx.Response, default: float) -> float:
    """Retry-After 可能是秒数，也可能是 HTTP 日期。"""
    raw = resp.headers.get("Retry-After", "")
    if raw.isdigit():
        return float(raw)
    try:
        return max(0.0, parsedate_to_datetime(raw).timestamp() - time.time())
    except (TypeError, ValueError):
        return default


def get_json(client: httpx.Client, path: str, *, attempts: int = 3) -> Any:
    """只用于幂等的 GET。4xx 不重试。"""
    for attempt in range(1, attempts + 1):
        delay = random.uniform(0, 0.5 * 2**attempt)
        try:
            resp = client.get(path)
        except httpx.TransportError as exc:
            if attempt == attempts:
                raise
            logger.warning("请求 %s 失败，第 %d 次: %r", path, attempt, exc)
        else:
            if resp.status_code not in RETRY_STATUS or attempt == attempts:
                resp.raise_for_status()
                return resp.json()
            delay = min(retry_after(resp, delay), 60)
            logger.warning("请求 %s 返回 %d，第 %d 次", path, resp.status_code, attempt)
        time.sleep(delay)
    raise AssertionError("unreachable")
```

调用方创建并复用 client：`httpx.Client(base_url=..., timeout=httpx.Timeout(10, read=30))`。项目已经有 `tenacity` 时直接用它，不要再写一份。

测试不需要起服务，用 `httpx.Client(transport=httpx.MockTransport(handler))` 按顺序返回 503、200，并把 `time.sleep` 替换掉。

## 限流并发

```python
from __future__ import annotations

import asyncio
from collections.abc import Awaitable, Callable, Iterable
from typing import TypeVar

T = TypeVar("T")
R = TypeVar("R")


async def map_limited(
    fn: Callable[[T], Awaitable[R]], items: Iterable[T], *, limit: int = 10
) -> list[R | Exception]:
    """限制并发，结果与输入顺序一致，单项失败以异常对象返回。"""
    sem = asyncio.Semaphore(limit)

    async def one(item: T) -> R | Exception:
        async with sem:
            try:
                return await fn(item)
            except Exception as exc:
                return exc

    return await asyncio.gather(*(one(i) for i in items))
```

- 调用方必须检查结果里的异常：`failed = [r for r in results if isinstance(r, Exception)]`。
- `except Exception` 不会拦截 `CancelledError`，外层取消仍然有效。
- 几十万条数据时不要一次建完所有协程，改用 `asyncio.Queue` 加固定数量的 worker。
- 3.12+ 可以去掉 `TypeVar`，写成 `async def map_limited[T, R](...)`。

要「一个失败全部取消」时用 `TaskGroup`（3.11+）：

```python
async with asyncio.TaskGroup() as tg:
    user = tg.create_task(fetch_user(user_id))
    orders = tg.create_task(fetch_orders(user_id))
return user.result(), orders.result()
```

后台任务要保存引用，并把异常记下来：

```python
_tasks: set[asyncio.Task[None]] = set()


def _on_done(task: asyncio.Task[None]) -> None:
    _tasks.discard(task)
    if not task.cancelled() and (exc := task.exception()):
        logger.error("后台任务 %s 失败", task.get_name(), exc_info=exc)


def spawn(coro: Coroutine[Any, Any, None]) -> None:
    task = asyncio.create_task(coro)
    _tasks.add(task)
    task.add_done_callback(_on_done)
```

## 命令行脚本骨架

```python
"""订单导出工具。"""

from __future__ import annotations

import argparse
import logging
import os
import sys
import tempfile
from pathlib import Path

logger = logging.getLogger(__name__)


def write_atomic(path: Path, text: str) -> None:
    """先写同目录临时文件再替换，中途崩溃不会留下半截文件。"""
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.")
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as f:
            f.write(text)
        os.replace(tmp, path)
    except BaseException:
        os.unlink(tmp)
        raise


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("-v", "--verbose", action="store_true")
    args = parser.parse_args(argv)

    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s %(levelname)-7s %(name)s | %(message)s",
    )
    # 只放开自己的 DEBUG，否则第三方库的调试日志会把有用信息淹没
    logging.getLogger("orders").setLevel(logging.DEBUG if args.verbose else logging.INFO)

    token = os.environ.get("ORDER_API_TOKEN")
    if not token:
        print("缺少环境变量 ORDER_API_TOKEN", file=sys.stderr)
        return 2
    write_atomic(args.output, "id,amount\n")
    logger.info("已写入 %s", args.output)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
```

- `main` 返回退出码而不是到处 `sys.exit()`，便于测试直接调用 `main([...])`。约定 0 成功、1 执行失败、2 参数或配置错误。
- 密钥从环境变量读，不放命令行参数，否则会出现在 `ps` 和 shell 历史里。
- 模块顶层不做 IO、不发请求，否则一 import 就执行，也没法测试。
- `mkstemp` 创建的文件权限是 600。要给其他用户读时，替换前先 `os.chmod`。
- 日志和提示写 stderr，只有结果数据写 stdout，方便管道处理。

## 自定义异常

```python
class ServiceError(Exception):
    """服务层异常基类。"""

    def __init__(self, message: str, code: str = "UNKNOWN") -> None:
        super().__init__(message)
        self.code = code


class UserNotFoundError(ServiceError):
    def __init__(self, user_id: int) -> None:
        super().__init__(f"用户 {user_id} 不存在", "USER_NOT_FOUND")
        self.user_id = user_id


def load_user(repo: UserRepository, user_id: int) -> User:
    try:
        user = repo.find_by_id(user_id)
    except DatabaseError as exc:
        raise ServiceError(f"查询用户 {user_id} 失败") from exc
    if user is None:
        raise UserNotFoundError(user_id)
    return user
```

## pytest

```python
@pytest.fixture
def repo():
    return create_autospec(UserRepository, instance=True)


def test_load_user_returns_user(repo):
    expected = User(id=1, name="test")
    repo.find_by_id.return_value = expected

    result = load_user(repo, 1)

    assert result == expected
    repo.find_by_id.assert_called_once_with(1)


def test_load_user_raises_when_missing(repo):
    repo.find_by_id.return_value = None

    with pytest.raises(UserNotFoundError, match="999") as exc_info:
        load_user(repo, 999)

    assert exc_info.value.code == "USER_NOT_FOUND"


def test_load_user_keeps_cause(repo):
    repo.find_by_id.side_effect = DatabaseError("连接断开")

    with pytest.raises(ServiceError) as exc_info:
        load_user(repo, 1)

    assert isinstance(exc_info.value.__cause__, DatabaseError)


@pytest.mark.parametrize(("value", "expected"), [(1, 1), (2, 4), (-3, 9)])
def test_square(value, expected):
    assert square(value) == expected
```

## 项目结构与 pyproject.toml

```
project/
├── src/
│   └── shop/
│       ├── __init__.py
│       ├── models.py
│       ├── services.py
│       └── cli.py
├── tests/
│   ├── conftest.py
│   └── test_services.py
├── pyproject.toml
└── uv.lock
```

`src/` 布局能避免测试时误导入当前目录、而不是已安装的包。只有一两个文件的脚本不需要这套结构。

```toml
[project]
name = "shop"
version = "0.1.0"
requires-python = ">=3.10"
dependencies = ["httpx>=0.28"]

[project.scripts]
shop = "shop.cli:main"

[dependency-groups]
dev = ["pytest>=8", "ruff", "mypy"]

[build-system]
requires = ["hatchling"]
build-backend = "hatchling.build"

[tool.ruff]
line-length = 100

[tool.ruff.lint]
select = ["E", "F", "I", "UP", "B", "ASYNC"]

[tool.mypy]
strict = true

[tool.pytest.ini_options]
testpaths = ["tests"]
addopts = "-ra --strict-markers"
```

- 开发依赖放 `[dependency-groups]`（uv 和 pip 25.1+ 支持）。老工具链用 `[project.optional-dependencies]`，但它会随包一起发布。
- ruff 按 `requires-python` 决定建议哪些新语法，版本下限要写对。
- 老项目接入 mypy 时先不开 `strict`，按模块逐步收紧。
