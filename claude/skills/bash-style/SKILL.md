---
name: bash-style
description: Shell 脚本与命令块规范：禁止行尾注释、sudo tee 与 heredoc 写文件、set -e 失效场景、安全删除、macOS / WSL2 兼容。编写 .sh、Dockerfile、Makefile、compose 的 YAML，或 Markdown 里的 bash 代码块时使用。
---

# Shell 编写规范

项目自身规范优先于本技能。动手前先看脚本由谁执行（bash、sh、Alpine 的 ash、CI）、在哪些系统上跑（Linux、macOS、WSL）。

| 需要时再读 | 内容 |
|---|---|
| `references/script-patterns.md` | 完整脚本模板、重试、加锁、并发、GNU 与 BSD 差异表、bash 3.2 限制、WSL2 问题 |
| `references/docker-make.md` | 写或改 Dockerfile、compose、Makefile 时读 |

系统级危险操作（防火墙、内核参数、数据库 DDL）见 ops-safety。

## 1. 注释：禁止行尾注释

注释独占一行，写在命令上方。适用于 `.sh`、Markdown 里的命令块、Dockerfile、Makefile、YAML、`.env`。

```bash
# 发送请求
curl -X POST https://api.example.com/data

# 启动容器
docker run -d nginx
```

不只是风格问题，这些地方行尾 `#` 会直接出错：

- **Dockerfile**：`#` 只有在行首才是注释，`EXPOSE 8080 # web` 会把 `#` 和 `web` 当参数。
- **Makefile**：`DIR = build # 输出目录` 的值是带尾部空格的 `build `，拼路径就错。
- **续行**：`\` 后面加注释，续行失效，命令被截断。
- **heredoc**：里面的 `#` 是文件内容，不是注释。
- **zsh**：macOS 默认的交互式 zsh 不识别 `#` 注释，整行粘贴会把注释当参数执行。

## 2. 写文件

写 root 权限的文件用 `sudo tee`：

```bash
sudo tee /etc/myapp/config.yml > /dev/null << 'EOF'
server:
  port: 8080
EOF
```

- `sudo echo x > /etc/file` 会报权限不足，因为重定向由当前用户的 shell 执行。
- 不用 `sudo bash -c 'cat > ... << EOF'` 或 `sudo sh -c "echo '...' > ..."`，嵌套引号容易出错。
- 路径有空格就加双引号：`sudo tee "/etc/my app/a.conf"`。
- 含密钥的文件先建好权限再写内容，避免短暂可读：先 `sudo install -m 600 /dev/null /etc/myapp/secret.env`，再 `sudo tee`。
- 配置写坏会导致服务起不来时，先写临时文件，校验通过（如 `nginx -t`、`visudo -cf`）再替换，并保留备份。

追加内容必须可重复执行，直接 `tee -a` 跑两次就会写两行：

```bash
line='192.168.1.100 myserver'
grep -qxF -- "$line" /etc/hosts || printf '%s\n' "$line" | sudo tee -a /etc/hosts > /dev/null
```

## 3. Heredoc 引号

默认用带引号的 `'EOF'`，内容原样输出。只有确实要插入变量时才用不带引号的 `EOF`。

不带引号时，配置里原本的 `$` 也会被展开，nginx 的 `$host` 会变成空字符串。两种变量混用时，转义不该展开的：

```bash
sudo tee /etc/nginx/conf.d/app.conf > /dev/null << EOF
server {
    server_name ${domain};
    location / {
        proxy_set_header Host \$host;
        proxy_pass http://127.0.0.1:${port};
    }
}
EOF
```

- **内容里本身有单独一行 `EOF` 时必须换结束符**，如 `'CONF'`。否则 heredoc 提前结束，剩下的内容会被当成命令执行。写 Markdown 或脚本文件时最容易遇到，这类文件优先用编辑工具写，不用 heredoc。
- 结束符必须顶格，后面不能有空格。`<<-` 只去掉行首的 Tab，不去空格。

## 4. 脚本开头

```bash
#!/usr/bin/env bash
set -euo pipefail

# 一句话说明用途和用法
```

- 需要相对脚本定位文件时：`script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"`。不要假设当前目录就是脚本目录。
- 声明 `sh` 的脚本（Alpine 镜像、`/docker-entrypoint.d/`）不能用数组、`<<<`、`< <()`，也不要用 `[[ ]]`。Debian / Ubuntu 的 `sh` 是 dash，同样不支持。
- 写完运行 `bash -n 脚本` 和 `shellcheck 脚本`。告警逐条处理，确实要忽略时在上一行写 `# shellcheck disable=SC2086` 并说明原因。

## 5. `set -e` 不生效的场景

`set -e` 不是可靠的错误处理，以下情况脚本会带着错误继续跑：

| 写法 | 问题 | 改法 |
|---|---|---|
| `local x=$(cmd)`、`export X=$(cmd)` | 退出码是 `local` 的，永远为 0 | 先 `local x`，再单独一行 `x=$(cmd)` |
| `if f; then`、`f \|\| die`、`f && g` | 函数 `f` 内部整个关闭 `-e`，中间失败照样往下走 | 函数内关键步骤自己写 `\|\| return 1` |
| `echo "$(cmd)"` | 参数里的命令替换失败被忽略 | 先赋值给变量，再使用 |
| `x=$(a; b)` | 命令替换里不继承 `-e`，`a` 失败仍执行 `b` | 用 `a && b`，或 `shopt -s inherit_errexit`（bash 4.4+） |
| `done < <(cmd)`、`mapfile < <(cmd)` | 进程替换失败不会触发退出 | 先存进变量或临时文件，检查后再读 |

反过来，这些写法会让脚本**意外退出**：

- `((i++))` 在 `i` 为 0 时返回 1。用 `i=$((i + 1))`。
- 函数最后一行是 `[[ 条件 ]] && cmd`，条件不成立时函数返回 1，调用处随即退出。改用 `if`。
- `grep` 没匹配返回 1，包括 `grep -c`。允许没匹配时写 `|| true`，但它也会掩盖文件不存在（退出码 2）。
- `pipefail` 下 `cmd | head -1`、`cmd | grep -q x`：右边提前结束，左边收到 SIGPIPE 返回 141。输出很大时，`if cmd | grep -q x` 会把「找到了」误判为没找到。先存进变量，再 `grep -q x <<< "$out"`。

## 6. 变量、引号、数组

- 变量默认加双引号：`"$file"`、`"$@"`。不加引号会按空格拆分，并展开通配符。
- 后面紧跟字母、数字、下划线时必须写 `${name}_suffix`。`$name_suffix` 是另一个变量。
- 默认值 `"${DB_HOST:-localhost}"`；必填参数 `"${1:?用法: deploy.sh <目录>}"`。
- 拼命令参数用数组，不要用字符串：

```bash
args=(--name web -p 8080:80)
if [[ -n "${network:-}" ]]; then
    args+=(--network "$network")
fi
docker run -d "${args[@]}" nginx
```

- `cmd | while read ...` 的循环在子 shell 里，循环内改的变量出来就没了。改用 `while ...; done < <(cmd)`。
- 逐行读取写全：`while IFS= read -r line || [[ -n "$line" ]]`。漏掉后半句会丢掉没有换行符的最后一行。
- 循环体里的 `ssh`、`ffmpeg`、`docker exec -i` 会吃掉循环的标准输入，只处理第一行就结束。给它们加 `< /dev/null`（ssh 用 `-n`）。
- 遍历文件用 `for f in ./*.log`，不解析 `ls`。没有匹配时 `$f` 就是字面的 `./*.log`，循环里先 `[[ -e "$f" ]] || continue`。递归时用 `find ... -print0` 配 `read -r -d ''`。
- `.env` 不要直接 `source`：值里有空格会报错，有 `$()` 会被执行。只取需要的那一项。
- 不用 `eval`。

## 7. 安全删除

```bash
# 变量为空或未设置时立即报错退出，不会变成 rm -rf /*
rm -rf -- "${build_dir:?}"/*

# 连隐藏文件一起清空目录，保留目录本身
find "${build_dir:?}" -mindepth 1 -delete
```

- `:?` 只防空值，防不了 `/`、`.`、`/home` 这类错误的值。路径来自参数或配置时，先确认它在预期的父目录之下。
- 写成 `cd "$dir" && rm -rf ./*`，不要分成两行。没有 `set -e` 时 `cd` 失败，删的就是当前目录。
- 删除范围不确定时，先把 `rm` 换成 `ls -d` 或 `find ... -print` 看一遍。
- 删数据库目录、数据卷、别人的文件之前，必须先得到用户确认。

## 8. 清理、报错与重复执行

```bash
tmp_dir="$(mktemp -d)"
trap 'rm -rf -- "${tmp_dir:?}"' EXIT
```

- `trap ... EXIT` 在正常结束、出错退出、Ctrl+C 时都会执行，但 `kill -9` 时不会。
- trap 里用到的变量不能是函数的 `local`，触发时函数已经返回，会报未绑定变量。同一信号再次 `trap` 会覆盖前一个。
- 错误信息写到标准错误并返回非零：`echo "docker 未安装" >&2; exit 1`。
- 检查命令是否存在用 `command -v docker > /dev/null 2>&1`，不用 `which`。
- 脚本应当能重复执行：`mkdir -p`、`ln -sfn`、`rm -f`、先判断再创建。
- 不要改使用者的全局配置（`git config --global`、`go env -w`、`npm config set`），用环境变量或命令行参数。
- 密钥不放命令行参数，`ps` 和历史记录都能看到。用标准输入或环境变量，如 `docker login --password-stdin`。

## 9. 平台差异

- macOS 自带 bash 3.2，没有关联数组、`mapfile`、`${x,,}`；`set -u` 下展开空数组会报错。sed、date、stat 是 BSD 版，参数不同。差异表在 `references/script-patterns.md`。
- `sed -i` 两边都能用的写法：`sed -i.bak 's/a/b/' file && rm -f file.bak`。
- 报错 `$'\r': command not found`、`env: 'bash\r'` 或 `set: pipefail: invalid option name`，是文件用了 CRLF 换行。用 `sed -i.bak $'s/\r$//' 脚本` 修复，并在 `.gitattributes` 写 `*.sh text eol=lf`。
- WSL2 里项目放在 Linux 文件系统（`~/`），不要放 `/mnt/c`：IO 慢很多，`chmod` 默认不生效，文件监听也收不到事件。

## 10. 文档里的命令块

- 同样遵守以上规则，保证整块复制就能执行。不写 `$ ` 提示符，输出单独放一个代码块。
- 需要替换的值写成 `<服务器IP>` 这样的占位符，并在代码块前说明。
- 危险命令（删除、覆盖、重启）单独成块，前面一行写明影响，不要夹在普通命令中间。
- 后一条依赖前一条时用 `&&` 连接。粘贴多行时，前一条失败后面照样执行。
- 命令块里又包含代码块时，外层用四个反引号。
