# Dockerfile、compose、Makefile

## Dockerfile

Go 服务的多阶段构建，其他语言按同样的分层顺序调整：

```dockerfile
# syntax=docker/dockerfile:1
FROM golang:1.26-bookworm AS build
WORKDIR /src
# 先只复制依赖清单，源码改动时这一层缓存仍然有效
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /out/app ./cmd/server

FROM debian:bookworm-slim
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates tzdata curl \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --uid 10001 --no-create-home app \
    && install -d -o app -g app /data
COPY --from=build /out/app /usr/local/bin/app
USER app
WORKDIR /data
EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
    CMD ["curl", "-fsS", "-o", "/dev/null", "http://127.0.0.1:8080/health"]
ENTRYPOINT ["/usr/local/bin/app"]
```

**层缓存**
- 顺序从不常变到常变：基础包、依赖清单、安装依赖、源码、构建。先 `COPY . .` 再装依赖，会让每次改代码都重装依赖。
- 各语言的依赖清单：Java 是 `pom.xml`；Node 是 `package.json` 加锁文件，用 `npm ci` 或 `pnpm install --frozen-lockfile`；Python 是 `pyproject.toml` 加 `uv.lock`，用 `uv sync --locked --no-dev --no-install-project`。
- `apt-get update` 与 `install` 写在同一个 `RUN`，否则 `update` 命中旧缓存，安装时报 404。
- 前一层创建的文件，后一层 `rm` 不会减小镜像，要在同一个 `RUN` 里清理。
- `.dockerignore` 至少排除 `.git`、`node_modules`、`.venv`、`target`、`dist`、`.env`。

**启动与信号**
- `ENTRYPOINT` / `CMD` 用 exec 形式（JSON 数组）。shell 形式下 1 号进程是 `sh`，不转发 SIGTERM，`docker stop` 会等满 10 秒再强杀，优雅停机不执行。
- exec 形式不展开变量。需要 `$JAVA_OPTS` 时写 `ENTRYPOINT ["sh", "-c", "exec java $JAVA_OPTS -jar /app/app.jar"]`，`exec` 不能省。
- 程序会启动子进程（ffmpeg、浏览器）时加 `tini`，或在 compose 设 `init: true`，用来回收僵尸进程。

**密钥**
- `ARG`、`ENV`、`COPY` 进去的密钥都留在镜像层里，后面删除也能从历史中取出。运行时密钥用环境变量或挂载文件；构建时密钥用 BuildKit：

```dockerfile
RUN --mount=type=secret,id=npmrc,target=/root/.npmrc npm ci
```

```bash
docker build --secret id=npmrc,src="$HOME/.npmrc" -t app .
```

**其他**
- 用非 root 用户运行。写入的目录要提前建好并改属主；bind mount 目录的属主以宿主机为准，UID 不一致会写不进去。
- 基础镜像写明确的版本标签，不用 `latest`。
- Alpine 用 musl，JNI 库、部分 Python 预编译包、Chromium 会加载失败，报错往往是「找不到库」而不是「不兼容」。遇到时换 Debian slim。
- slim、alpine 镜像里可能没有 `tzdata`、`ca-certificates`、`curl`，缺了分别表现为时区设置无效、HTTPS 证书错误、健康检查永远失败。
- 从 Windows 构建时脚本会丢失可执行位，`COPY --chmod=755 entrypoint.sh /`（需要 BuildKit）。
- `docker build --check .` 可以只检查不构建。

## compose

```yaml
services:
  db:
    image: postgres:16-alpine
    restart: unless-stopped
    environment:
      POSTGRES_USER: app
      POSTGRES_DB: app
      POSTGRES_PASSWORD: ${DB_PASSWORD:?请在 .env 设置 DB_PASSWORD}
    volumes:
      - db-data:/var/lib/postgresql/data
    healthcheck:
      # 首次初始化期间只监听 unix socket，指定 -h 才能避免过早判定就绪
      test: ["CMD-SHELL", "pg_isready -h 127.0.0.1 -U $$POSTGRES_USER -d $$POSTGRES_DB"]
      interval: 5s
      timeout: 3s
      retries: 20
      start_period: 10s

  app:
    build: .
    restart: unless-stopped
    depends_on:
      db:
        condition: service_healthy
    environment:
      DB_HOST: db
      DB_PASSWORD: ${DB_PASSWORD}
    ports:
      - "127.0.0.1:8080:8080"
    stop_grace_period: 30s
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"

volumes:
  db-data:
```

**启动顺序**
- `depends_on: [db]` 只保证容器先启动，不等服务就绪。要等就绪必须配 `healthcheck` 加 `condition: service_healthy`。一次性迁移任务用 `service_completed_successfully`。
- 只在启动时有效。运行中数据库重启，应用仍要自己重连。
- 健康检查在容器内执行，用到的命令必须在镜像里存在。

**变量**
- 必填变量用 `${X:?提示}`，漏配时立即报错。密码不要写默认值，否则会原样带到生产。
- 命令里要传给容器的 `$` 写成 `$$`，否则被 compose 提前替换。
- 优先级：当前 shell 的环境变量高于 `.env`。改了 `.env` 不生效时先检查 shell 里是否有同名变量。`docker compose config` 可以看最终结果，但会明文打印密码，不要贴出来。
- `environment` 会覆盖镜像里的 `ENV`。
- 端口加引号。Compose v1 用 YAML 1.1，会把 `22:22` 解析成六十进制数字；v2 已无此问题，但其他 YAML 工具仍可能误读。

**网络与数据**
- 端口默认绑定 `0.0.0.0`，并且 Docker 直接写 iptables，会绕过 ufw。只给本机用的端口写 `127.0.0.1:`，数据库一般不需要映射端口。
- 容器之间用服务名加**容器内端口**访问，不是宿主机映射端口。容器里的 `localhost` 是它自己。
- `docker compose down -v` 会删除数据卷，执行前必须得到用户确认。
- PostgreSQL / MySQL 的初始化脚本目录只在数据目录为空时执行一次，之后改脚本不会生效。
- bind mount 单个文件时，用 `mv` 或 `sed -i` 替换宿主机文件会换掉 inode，容器里看到的仍是旧内容，需要重启容器，或改为挂载目录。
- 不限制日志大小时，`json-file` 会一直增长到占满磁盘。

**更新**
- 只更新一个服务：`docker compose up -d --build --no-deps app`。不加 `--no-deps` 可能连带重建依赖的服务。
- 不要对数据库用 `--force-recreate`，配置没变时让它保持运行。
- 后端容器重建后 IP 会变，nginx 的 `proxy_pass` 写死域名时只在启动时解析一次，要一并 `docker compose restart nginx`。
- `version:` 字段在 Compose v2 中已废弃，新项目不写。目标机只有 v1（`docker-compose` 命令）时必须保留。

## Makefile

```make
SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c
.DEFAULT_GOAL := help

BIN := dist/app

.PHONY: help build test clean

help:
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F ':.*## ' '{printf "%-10s %s\n", $$1, $$2}'

build: ## 编译到 dist/
	mkdir -p $(dir $(BIN))
	go build -o $(BIN) ./cmd/server

test: ## 运行测试
	go test -race ./...

clean: ## 删除构建产物
	rm -rf -- dist
```

`##` 说明写在目标行尾是 `help` 目标的数据来源，属于行尾注释规则的例外。

- 命令行必须以 Tab 开头，空格会报 `missing separator`。
- **每一行是独立的 shell**，`cd sub` 对下一行无效，写成 `cd sub && make`。
- shell 变量写 `$$var`，单个 `$` 会被 make 展开。
- 不产生同名文件的目标都加 `.PHONY`，否则目录里有个叫 `test` 的文件时 `make test` 什么都不做。
- 变量赋值不加行尾注释，值会带上尾部空格。
- 默认 `SHELL` 是 `/bin/sh`，用了 bash 语法就要设置 `SHELL`。`.SHELLFLAGS` 需要 GNU make 3.82+，macOS 自带的 3.81 会忽略它，关键命令仍要用 `&&` 连接。
