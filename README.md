# agent-config

个人 AI 编码助手配置，主力是 Claude Code，Antigravity 作为替补。通过软链接安装，改仓库即时生效。

| 工具        | 规则                                            | 技能                                               |
| ----------- | ----------------------------------------------- | -------------------------------------------------- |
| Claude Code | `claude/` → `~/.claude/`                        | `claude/skills/`                                   |
| Antigravity | `antigravity/GEMINI.md` → `~/.gemini/GEMINI.md` | 共用 `claude/skills/` → `~/.gemini/config/skills/` |

Antigravity 不展开文件引用（1.6.1 实测），所以它的规则是一份独立的精简版。改了 Claude 的核心规则，记得看看 `GEMINI.md` 要不要跟着改。

```bash
./install.sh --dry-run
./install.sh
```

同名文件会先备份到 `~/.agent-config-backup/`，其他技能和配置不受影响。安装后不要移动本仓库，也不要切到没有这些目录的旧提交，否则链接会失效。

## 内容

### 规则 `claude/rules/`

| 规则        | 作用                                                                   |
| ----------- | ---------------------------------------------------------------------- |
| `core`      | 常驻。不篡改测试、不掩盖错误、不过度设计，以及 Redis、日期计算两条底线 |
| `language`  | 常驻。默认使用简体中文                                                 |
| `file-size` | 改代码文件时加载。单文件行数上限，项目可覆盖                           |
| `risky-ops` | 改脚本、容器、SQL 文件时加载。高风险操作的底线                         |

`*.local.md` 只在本机生效，不提交，用来放内部项目细则。

### 技能 `claude/skills/`

| 类别 | 技能                                                                                                                                                                              |
| ---- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 语言 | `java-dev`、`go-dev`、`frontend-dev`、`python-dev`                                                                                                                                |
| 后端 | `api-design-safety`、`async-task-pattern`、`multi-tenant-safety`、`query-performance-safety`、`redis-safety`、`storage-url-safety`、`streaming-export-safety`、`time-zone-safety` |
| 通用 | `bash-style`、`ops-safety`、`external-system-debugging`、`refactor-safety`（含字段映射与数据同步）                                                                                |
| 流程 | `spec-review`（对照规范和需求审查）、`ruanzhu`（生成软著源代码文档）                                                                                                              |

### 命令 `claude/commands/`

`/commit-msg`（生成提交信息）、`/design`（技术设计文档、界面检查）。生成软著文档直接用技能 `/ruanzhu`。

### Hook `claude/hooks/`

`fe-format.sh`：改完前端文件后自动执行 prettier（仅当 `package.json` 直接声明）和 `eslint --fix`，依赖 `jq`，项目需先装好依赖。安装脚本只链接文件，不会启用它，需要在用到的前端项目的 `.claude/settings.local.json` 里配置：

```json
{
  "hooks": {
    "PostToolUse": [
      {
        "matcher": "Edit|Write",
        "hooks": [{ "type": "command", "command": "~/.claude/hooks/fe-format.sh", "timeout": 60 }]
      }
    ]
  }
}
```

## 配合使用

- 查 bug：内置 `/code-review`；简化代码：内置 `/simplify`
- 需求梳理、计划、TDD、调试：`superpowers` 插件
- 界面设计：`ui-ux-pro-max` 插件
- 语言服务：`gopls-lsp`、`jdtls-lsp`、`typescript-lsp`、`pyright-lsp` 插件
- 代码检索：CodeGraph，只在执行过 `codegraph init` 的项目里生效

新增内容前先确认内置功能和插件没有覆盖。这里只放自己的约定和踩过的坑。

## 换新机器

```bash
git clone https://github.com/thofx/agent-config.git ~/projects/agent-config
cd ~/projects/agent-config
./install.sh

claude plugin marketplace add nextlevelbuilder/ui-ux-pro-max-skill
claude plugin install ui-ux-pro-max@ui-ux-pro-max-skill
# Antigravity 单独装一份，会自动转换 Claude 插件格式
agy plugin install ~/.claude/plugins/marketplaces/ui-ux-pro-max-skill
for p in superpowers context7 security-guidance gopls-lsp jdtls-lsp typescript-lsp pyright-lsp; do
  claude plugin install "${p}@claude-plugins-official"
done

npx skills add vercel-labs/agent-browser -g -s agent-browser
npx skills add mattpocock/skills -g -s resolving-merge-conflicts

# 注册 MCP，并写入 settings.json 的权限和 UserPromptSubmit hook
npm install -g @colbymchenry/codegraph
codegraph install --target claude --location global --yes
```

`*.local.md` 不在仓库里，需要从旧机器手动拷贝。

## 日常维护

| 想做什么             | 怎么做                                                |
| -------------------- | ----------------------------------------------------- |
| 修改规则或技能       | 直接改仓库里的文件，新会话生效，然后提交              |
| 新增、改名或删除一项 | 改完再运行 `./install.sh`，会补上新链接并清理失效链接 |
| 恢复被替换的文件     | 删掉对应的链接，从 `~/.agent-config-backup/` 拷回来   |
| 检查是否生效         | 在会话里问一句「前端首选是什么」，或查看 `/skills`    |
