#!/usr/bin/env bash
# 把本仓库的配置软链接到 Claude Code 和 Antigravity 的用户目录。可重复执行。
# 只处理本仓库包含的同名项：已有的先移到备份目录，其他技能和配置不动。
# 用法：./install.sh [--dry-run]
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
backup="${HOME}/.agent-config-backup/$(date +%Y%m%d-%H%M%S)-$$"
dry=0
case "${1:-}" in
  "") ;;
  --dry-run) dry=1 ;;
  *) echo "用法：$0 [--dry-run]" >&2; exit 2 ;;
esac

run() { if [[ ${dry} -eq 0 ]]; then "$@"; fi; }

# link <仓库内路径> <HOME 内路径>
link() {
  local from="${root}/$1" to="${HOME}/$2"
  if [[ -L "${to}" && "$(readlink "${to}")" == "${from}" ]]; then return; fi
  run mkdir -p "$(dirname "${to}")"
  if [[ -e "${to}" || -L "${to}" ]]; then
    echo "备份 ~/$2"
    run mkdir -p "$(dirname "${backup}/$2")"
    run mv "${to}" "${backup}/$2"
  fi
  echo "链接 ~/$2"
  run ln -s "${from}" "${to}"
}

# link_dir <仓库内目录> <HOME 内目录>：逐项链接，并清理仓库里已删除的项留下的失效链接
link_dir() {
  local item old
  for item in "${root}/$1"/*; do
    # 目录为空或已从仓库删除时，通配符会原样留下
    [[ -e "${item}" ]] || continue
    link "$1/$(basename "${item}")" "$2/$(basename "${item}")"
  done
  for old in "${HOME}/$2"/*; do
    if [[ -L "${old}" && ! -e "${old}" && "$(readlink "${old}")" == "${root}/"* ]]; then
      echo "移除失效链接 ~/$2/$(basename "${old}")"
      run rm "${old}"
    fi
  done
}

link claude/CLAUDE.md .claude/CLAUDE.md
# templates 已从仓库移除，保留在这里是为了清理旧版留下的链接
for dir in rules skills commands hooks templates; do
  link_dir "claude/${dir}" ".claude/${dir}"
done

link antigravity/GEMINI.md .gemini/GEMINI.md
link_dir claude/skills .gemini/config/skills

if [[ -d "${backup}" ]]; then echo "原文件已备份到 ${backup}"; fi
if [[ ${dry} -eq 1 ]]; then echo "（预览，未改动任何文件）"; else echo "完成，重启工具后生效"; fi
