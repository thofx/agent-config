#!/usr/bin/env bash
# PostToolUse(Edit|Write)：前端文件改完自动 prettier + eslint --fix
# - 只处理 .vue/.ts/.tsx/.json，项目装了 prettier 或 eslint 之一即可
# - prettier 只在 package.json 直接声明时才用：间接依赖带进来的会用默认风格，与 eslint 格式化方案冲突
# - HEAD 版本本来就不符合 prettier 的存量文件跳过，避免整文件重排混进无关 diff
# - eslint 修不掉的错误以 exit 2 回传给 Claude
f=$(jq -r '.tool_input.file_path // .tool_response.filePath // empty')
[[ -f "$f" && "$f" =~ \.(vue|ts|tsx|json)$ ]] || exit 0
d=$(dirname "$f")
while [[ "$d" != "/" && ! -x "$d/node_modules/.bin/prettier" && ! -x "$d/node_modules/.bin/eslint" ]]; do d=$(dirname "$d"); done
[[ "$d" != "/" ]] || exit 0
cd "$d" || exit 0
rel=${f#"$d"/}
if [[ -x node_modules/.bin/prettier ]] && jq -e '(.dependencies // {}) + (.devDependencies // {}) | has("prettier")' package.json >/dev/null 2>&1; then
  if git cat-file -e "HEAD:./$rel" 2>/dev/null; then
    git show "HEAD:./$rel" | node_modules/.bin/prettier --check --stdin-filepath "$rel" >/dev/null 2>&1 || exit 0
  fi
  node_modules/.bin/prettier --write --log-level warn "$f" >/dev/null 2>&1
fi
if [[ "$f" =~ \.(vue|ts|tsx)$ && -x node_modules/.bin/eslint ]]; then
  # VSCODE_PID 让 @antfu/eslint-config 进入编辑器模式：只提示未使用的 import，不自动删除，
  # 否则分步编辑时刚加的 import 会被删掉
  out=$(env -u CI VSCODE_PID=1 node_modules/.bin/eslint --fix "$f" 2>&1) || { echo "$out" | tail -20 >&2; exit 2; }
fi
exit 0
