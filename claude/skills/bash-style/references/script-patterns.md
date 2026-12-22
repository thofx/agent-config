# Shell 脚本模式与平台差异

## 脚本模板

带参数、临时目录和清理的脚本从这里开始。十几行的小脚本只要文件头，不必套模板。

```bash
#!/usr/bin/env bash
set -euo pipefail

# 打包目录并输出校验和
# 用法: pack.sh [-n] [-o 输出目录] <源目录>
#   -n  只显示将执行的操作

log() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*" >&2; }
die() { log "错误: $*"; exit 1; }
usage() { sed -n '4,6s/^# \{0,1\}//p' "${BASH_SOURCE[0]}" >&2; }

dry_run=0
out_dir="dist"
while getopts ':no:h' opt; do
    case "$opt" in
        n) dry_run=1 ;;
        o) out_dir="$OPTARG" ;;
        h) usage; exit 0 ;;
        :) usage; die "-$OPTARG 缺少参数" ;;
        *) usage; die "未知选项 -$OPTARG" ;;
    esac
done
shift $((OPTIND - 1))

if (($# != 1)); then
    usage
    exit 2
fi
src="$1"
[[ -d "$src" ]] || die "目录不存在: $src"
command -v tar > /dev/null 2>&1 || die "需要 tar"

run() {
    if ((dry_run)); then
        printf '将执行:' >&2
        printf ' %q' "$@" >&2
        printf '\n' >&2
        return 0
    fi
    "$@"
}

tmp_dir="$(mktemp -d)"
trap 'rm -rf -- "${tmp_dir:?}"' EXIT

archive="$(basename "$src").tar.gz"
tar -czf "$tmp_dir/$archive" -C "$src" .
run mkdir -p "$out_dir"
run mv -f "$tmp_dir/$archive" "$out_dir/$archive"
((dry_run)) || log "完成: $out_dir/$archive"
```

- 日志走标准错误，标准输出只留结果，便于 `x=$(script)`。
- 先在临时目录生成，成功后再 `mv` 到目标位置，失败时不会留下半截产物。跨文件系统的 `mv` 不是原子操作，要求原子时把临时文件建在目标目录里。
- `getopts` 只支持短选项。需要长选项时用 `while (($#)); do case "$1" in ... esac; done`，不要用 `getopt`，macOS 版不兼容。

## 重试

```bash
# 用法: retry 次数 命令...
retry() {
    local max="$1" n=1
    shift
    until "$@"; do
        if ((n >= max)); then
            return 1
        fi
        sleep $((n * 2))
        n=$((n + 1))
    done
}

retry 3 curl -fsS --max-time 10 -o out.json https://api.example.com/health
```

- `curl` 默认把 4xx / 5xx 当成功，脚本里必须加 `-f`。`-sS` 表示不显示进度但保留错误。始终设 `--max-time` 或 `--connect-timeout`。
- `until` 的条件里 `set -e` 不生效。被重试的是函数时，函数内部要自己检查每一步。
- 等待服务就绪要有上限，不要写死 `sleep 30`，也不要无限循环。

## 防止重复运行

```bash
exec 9> "/tmp/myjob.$(id -u).lock"
flock -n 9 || { echo "已有实例在运行" >&2; exit 0; }
```

锁随进程退出自动释放，不需要清理锁文件。不要用「文件存在就退出」的 PID 文件，崩溃后会永远卡住。macOS 没有 `flock`，用 `mkdir 锁目录`（原子操作）加 trap 清理。

脚本里启动的后台进程会继承 fd 9，脚本退出后锁仍被占用。启动时加 `9>&-`。

## 并发

```bash
# 最多 4 个并发，任意一个失败则整体返回非零
find . -name '*.png' -print0 | xargs -0 -P 4 -n 1 optipng -quiet
```

自己管理后台任务时，`wait` 不带参数永远返回 0，要逐个等待：

```bash
pids=()
for host in web1 web2; do
    deploy "$host" &
    pids+=("$!")
done
failed=0
for pid in "${pids[@]}"; do
    wait "$pid" || failed=1
done
exit "$failed"
```

## 数组与文件名

```bash
# 兼容 bash 3.2，文件名可以有空格和换行
files=()
while IFS= read -r -d '' f; do
    files+=("$f")
done < <(find "$src" -type f -name '*.log' -print0)

# bash 3.2 在 set -u 下直接展开空数组会报错，先判断数量
if ((${#files[@]} > 0)); then
    gzip -- "${files[@]}"
fi
```

远程执行时参数会被远端 shell 再解析一次，带空格的值要转义：`ssh host "ls -- $(printf '%q' "$dir")"`。多行命令用 `ssh host 'bash -s' -- "$arg" << 'EOF'`。

## bash 3.2 限制（macOS 自带）

macOS 的 `/bin/bash` 停在 3.2。脚本要给 macOS 用户跑时避开下列特性，或者在开头检查 `BASH_VERSINFO` 并提示安装新版：

| 不可用 | 起始版本 | 替代 |
|---|---|---|
| `declare -A` | 4.0 | `case` 语句，或两个平行数组 |
| `mapfile` / `readarray` | 4.0 | `while IFS= read -r` 循环 |
| `${x,,}`、`${x^^}` | 4.0 | `tr '[:upper:]' '[:lower:]'` |
| `&>>` | 4.0 | `>> file 2>&1` |
| `"${a[@]}"`（空数组且 `set -u`） | 4.4 修复 | `${a[@]+"${a[@]}"}` 或先判断数量 |
| `shopt -s inherit_errexit` | 4.4 | 命令替换里用 `&&` 连接 |

## GNU 与 BSD 差异

| 用途 | GNU（Linux） | BSD（macOS） | 两边都可用 |
|---|---|---|---|
| 原地替换 | `sed -i 's/a/b/' f` | `sed -i '' 's/a/b/' f` | `sed -i.bak 's/a/b/' f && rm -f f.bak` |
| 扩展正则 | `sed -r` | `sed -E` | `sed -E` |
| 日期加减 | `date -d '1 day ago' +%F` | `date -v-1d +%F` | 用 python3，或按系统分支 |
| 时间戳转日期 | `date -d @0` | `date -r 0` | 按系统分支 |
| 文件大小 | `stat -c %s f` | `stat -f %z f` | `wc -c < f` |
| 绝对路径 | `readlink -f`、`realpath` | 较旧的 macOS 没有 | `cd "$(dirname "$f")" && pwd` |
| 校验和 | `sha256sum` | `shasum -a 256` | `openssl dgst -sha256` |
| Perl 正则 | `grep -P` | 不支持 | `grep -E` 或 `perl -ne` |
| Base64 不换行 | `base64 -w0` | 默认不换行 | `base64 \| tr -d '\n'` |
| 输入为空时不执行 | `xargs -r` | 较旧版本没有 `-r` | 先判断输入是否为空 |
| 命令超时 | `timeout 10 cmd` | 没有 | 装 coreutils 后用 `gtimeout` |

Alpine 的 busybox 又是另一套精简实现，`grep -P`、`date -d '1 day ago'` 等可能不可用，写镜像内脚本时要在目标镜像里实测。

判断系统用 `case "$(uname -s)" in Darwin) ... ;; Linux) ... ;; esac`。

## WSL2

- **性能**：`/mnt/c` 通过 9p 协议访问 Windows 文件，`git status`、`npm install`、编译这类大量小文件的操作明显变慢。代码放 `~/` 下，Windows 侧用 `\\wsl$` 访问。Docker 的 bind mount 也一样。
- **文件监听**：`/mnt/c` 上的改动不触发 inotify，Vite、webpack 的热更新会失效。
- **权限**：`/mnt/c` 上的权限由 Windows 属性推算，普通文件一般显示为 777，默认配置下 `chmod` 不能真正改成 600，SSH 会以权限过宽为由拒绝使用上面的私钥。私钥放 `~/.ssh`；确实需要时在 `/etc/wsl.conf` 的 `[automount]` 配 `options = "metadata"`。
- **可执行位**：Windows 侧打包或提交的脚本会丢失可执行位。用 `git update-index --chmod=+x 脚本` 记录到仓库，Dockerfile 里再 `RUN chmod +x` 兜底。
- **误用 Windows 程序**：WSL 会把 Windows 的 `PATH` 接在后面，没装 Linux 版 `node`、`npm`、`python` 时会执行到 `/mnt/c/...` 下的程序，报错很怪。用 `command -v npm` 确认路径。
- **换行符**：在 Windows 编辑器或 Windows 版 git 里处理过的脚本可能变成 CRLF，用 `file 脚本` 查看是否有 `CRLF`。
- **systemd**：需要 `/etc/wsl.conf` 里 `[boot] systemd=true`，修改后在 Windows 侧执行 `wsl --shutdown` 才生效。

## 参考

- Google Shell Style Guide: https://google.github.io/styleguide/shellguide.html
- Bash Pitfalls: https://mywiki.wooledge.org/BashPitfalls
- ShellCheck: https://www.shellcheck.net/
