---
description: 分析改动并生成提交信息和可复制的提交命令，不执行提交
argument-hint: "[all]"
---

为当前改动生成提交信息。**只输出，不执行 `git add` 和 `git commit`。**

参数：「$ARGUMENTS」。包含 `all` 时分析全部改动；否则只分析已暂存的，没有暂存内容再看全部改动。

## 1. 收集

```bash
git status --short
git log -10 --pretty=format:'%s'
git diff --cached --stat
git diff --cached
```

分析全部改动时用 `git diff HEAD`，并直接读未跟踪文件，它们不会出现在 diff 里。

## 2. 检查，有问题先提醒

- 疑似密钥、密码、`.env`、证书：列出文件和行号，不输出内容，并且不放进提交命令。
- 与主题无关的文件、调试输出、临时文件、大文件：指出来。
- 包含几件不相关的事：建议拆成几次提交，分别给出信息和命令。

## 3. 写

- **先跟随仓库**：项目规范和最近 10 条提交的写法（scope、标点、语言、正文格式）。没有明显风格时用 `<type>: 中文主题`。
- type：`feat` 新功能，`fix` 修 bug，`refactor` 不改变行为，`perf` 性能，`style` 只改格式，`docs` 文档，`test` 测试，`chore` 构建、依赖、配置。
- 主题只说一件事，不超过 50 个字符，写结果，不写「修改了某文件」。
- 正文用列表，写改了什么、为什么改；改动小就省略。有不兼容改动、需要执行迁移或改配置时必须写明。
- 不加 emoji、AI 声明、`Co-Authored-By`。

## 4. 输出

先用一两句话说明判断依据和第 2 步的提醒，改动文件多时附一张「文件 / 改动 / 说明」表，再给出可直接复制的命令：

```bash
git add src/order/service.go src/order/service_test.go
git commit -F - <<'EOF'
fix: 修复并发下单时库存扣减为负

- 扣减改为带条件更新，影响行数为 0 时返回库存不足
- 补充并发下单的测试
EOF
```

- 只分析已暂存内容时省略 `git add`，避免带进没看过的改动。需要时逐个列文件，不用 `git add -A`。
- 必须用 heredoc，结束标记写成 `'EOF'`，防止 `$` 和反引号被展开。不要写 `-m "标题\n- 要点"`，`\n` 不会换行，正文会挤进标题。
- 提交后可用 `git log -1 --pretty=format:'%s%n---%n%b'` 检查标题和正文是否分开。
