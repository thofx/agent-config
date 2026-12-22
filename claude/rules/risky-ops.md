---
paths:
  - "**/*.{sh,bash,sql}"
  - "**/*Dockerfile*"
  - "**/*compose*.{yml,yaml}"
  - "**/{Makefile,*.mk}"
---

# 脚本、容器与 SQL 的底线

细节见 `ops-safety`（执行系统命令、Docker、DDL）和 `bash-style`（写脚本）。

- 执行系统级命令前，说明影响范围、风险等级和完整的回滚步骤；高风险的等确认。
- 先只读诊断，一次只改一处，验证后再继续。改 A 出问题就先恢复 A，不去动 B。用户说正常的配置不改。
- 不执行 `docker compose down -v`、`docker system prune --volumes`、没有 `WHERE` 的 `UPDATE` / `DELETE`、`DROP`，除非用户明确要求，并且备份已确认能恢复。
- 大表 DDL 先设锁等待超时。PostgreSQL 加索引用 `CONCURRENTLY`，MySQL 写明 `ALGORITHM` 和 `LOCK`。
- 密码不写进镜像、compose 文件、脚本和命令行参数。
- Bash 脚本以 `#!/usr/bin/env bash` 和 `set -euo pipefail` 开头；变量写成 `"${var}"`，可选的给默认值 `"${VAR:-默认值}"`；heredoc 默认用 `<<'EOF'`，写系统文件用 `sudo tee 文件 >/dev/null <<'EOF'`。
