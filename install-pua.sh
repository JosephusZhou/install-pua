#!/usr/bin/env bash
# pua 技能安装器 —— 交互式安装 / 升级 / 卸载（macOS / Linux，bash 3.2+）
#
# 用法：
#   bash install-pua.sh                  # 交互菜单
#   bash install-pua.sh install          # 安装 / 补装（仍会提示选 agent）
#   bash install-pua.sh upgrade          # 从 GitHub 拉最新后刷新已装 agent
#   bash install-pua.sh uninstall        # 卸载（可选 1..N 个 agent 或全量）
#   bash install-pua.sh status           # 只看状态
#
# 非交互参数：
#   --agents=claude-code,codex   指定 agent（all / detected / 逗号列表）
#   --yes                        全部用默认值，不问
#   --force                      已装的也重装一遍
#   --purge                      卸载时连 ~/.agents/skills/pua* 与本地源码一起删
#   --source=<dir>               指定本地 pua 仓库根目录（跳过下载）
#
# Trae CN / Antigravity CLI / Qoder CN / WorkBuddy 四个走统一策略：
# 从 ~/.agents/skills 软链 pua* 到各自 skills 目录，不使用各家官方安装包。
#
# 环境变量：
#   PUA_REPO      git 仓库地址（默认 https://github.com/tanweai/pua.git）
#   PUA_ARCHIVE   tarball 地址（默认 GitHub main 分发包）
#   PUA_SRC       本地源码目录（默认 ~/.local/share/pua-src/pua-main）
#   PUA_SHARED    通用技能目录（默认 ~/.agents/skills）

set -euo pipefail

PUA_REPO="${PUA_REPO:-https://github.com/tanweai/pua.git}"
PUA_ARCHIVE="${PUA_ARCHIVE:-https://github.com/tanweai/pua/archive/refs/heads/main.tar.gz}"
SRC="${PUA_SRC:-$HOME/.local/share/pua-src/pua-main}"
SHARED="${PUA_SHARED:-$HOME/.agents/skills}"
STATE_DIR="$HOME/.local/state/pua"
STATE_FILE="$STATE_DIR/state.env"

ASSUME_YES=0
FORCE=0
PURGE=0
AGENTS_SPEC=""
ACTION=""

AGENT_IDS="claude-code codex opencode pi omp minimax trae-cn antigravity qoder-cn workbuddy"
SELECTED=""

# ---------------------------------------------------------------- 输出
log()  { printf '%s\n' "$*"; }
ok()   { printf '\033[32m✔\033[0m %s\n' "$*"; }
warn() { printf '\033[33m⚠\033[0m %s\n' "$*"; }
err()  { printf '\033[31m✖\033[0m %s\n' "$*" >&2; }
step() { printf '\n\033[36m→\033[0m %s\n' "$*"; }

die() { err "$*"; exit 1; }

# ---------------------------------------------------------------- 输入
INPUT_FD=0
if [ ! -t 0 ] && [ -c /dev/tty ]; then
  if { exec 3</dev/tty; } 2>/dev/null; then
    INPUT_FD=3
  fi
fi

# read_line <var> <prompt> <default>
read_line() {
  _var="$1"; _prompt="$2"; _def="${3:-}"
  if [ "$ASSUME_YES" = "1" ]; then
    eval "$_var=\"\$_def\""
    return 0
  fi
  if [ -n "$_def" ]; then
    printf '%s [%s]: ' "$_prompt" "$_def"
  else
    printf '%s: ' "$_prompt"
  fi
  IFS= read -r _ans <&"$INPUT_FD" || _ans=""
  [ -z "$_ans" ] && _ans="$_def"
  eval "$_var=\"\$_ans\""
}

# ask_yes_no <prompt> <default y|n>
ask_yes_no() {
  if [ "$ASSUME_YES" = "1" ]; then
    [ "${2:-y}" = "y" ]; return $?
  fi
  printf '%s [%s]: ' "$1" "${2:-y}"
  IFS= read -r _yn <&"$INPUT_FD" || _yn=""
  [ -z "$_yn" ] && _yn="${2:-y}"
  case "$_yn" in y|Y|yes|YES) return 0 ;; *) return 1 ;; esac
}

# ---------------------------------------------------------------- agent 注册表
agent_label() {
  case "$1" in
    claude-code) echo "Claude Code" ;;
    codex)       echo "Codex" ;;
    opencode)    echo "opencode" ;;
    pi)          echo "pi" ;;
    omp)         echo "OMP (Oh My Pi)" ;;
    minimax)     echo "MiniMax Code" ;;
    trae-cn)     echo "Trae CN" ;;
    antigravity) echo "Antigravity CLI" ;;
    qoder-cn)    echo "Qoder CN" ;;
    workbuddy)   echo "WorkBuddy" ;;
  esac
}

agent_detect_dir() {
  case "$1" in
    claude-code) echo "$HOME/.claude" ;;
    codex)       echo "$HOME/.codex" ;;
    opencode)    echo "$HOME/.config/opencode" ;;
    pi)          echo "$HOME/.pi" ;;
    omp)         echo "$HOME/.omp" ;;
    minimax)     echo "$HOME/.minimax" ;;
    trae-cn)     echo "$HOME/.trae-cn" ;;
    antigravity) echo "$HOME/.gemini" ;;
    qoder-cn)    echo "$HOME/.qoder-cn" ;;
    workbuddy)   echo "$HOME/.workbuddy" ;;
  esac
}

# 同一 agent 可能要往多个 skills 目录里放软链（如 Antigravity 有两个候选目录）
agent_skills_dirs() {
  case "$1" in
    trae-cn)     echo "$HOME/.trae-cn/skills" ;;
    antigravity) echo "$HOME/.gemini/config/skills" ;;
    qoder-cn)    echo "$HOME/.qoder-cn/skills" ;;
    workbuddy)   echo "$HOME/.workbuddy/skills" ;;
  esac
}

# 只清理、不再写入的历史目录（旧版脚本可能在这里放过 pua* 软链）
agent_stale_dirs() {
  case "$1" in
    antigravity) echo "$HOME/.gemini/skills"; echo "$HOME/.gemini/antigravity/skills" ;;
  esac
}

# 安装形态说明
agent_mode_desc() {
  case "$1" in
    claude-code) echo "plugin（/pua:* 命令 + hooks + subagent）" ;;
    codex)       echo "共享目录直读 + /prompts:pua" ;;
    opencode)    echo "软链到 skills + /pua 命令（不读共享目录）" ;;
    pi)          echo "共享目录直读 + pi 扩展" ;;
    omp)         echo "共享目录直读 + pi 兼容扩展" ;;
    minimax)     echo "共享目录直读（无需安装文件）" ;;
    trae-cn)     echo "软链到 ~/.trae-cn/skills（不走官方 trae 包）" ;;
    antigravity) echo "软链到 ~/.gemini/config/skills（App/CLI/IDE 共用）" ;;
    qoder-cn)    echo "软链到 ~/.qoder-cn/skills（自己搭，官方无）" ;;
    workbuddy)   echo "软链到 ~/.workbuddy/skills（自己搭，官方无）" ;;
  esac
}

agent_detected() {
  case "$1" in
    claude-code)
      [ -d "$HOME/.claude" ] && return 0
      command -v claude >/dev/null 2>&1 && return 0
      [ -d "/Applications/Claude.app" ] && return 0
      return 1 ;;
    *)
      [ -d "$(agent_detect_dir "$1")" ] ;;
  esac
}

# 该 agent 是否已装 pua
agent_installed() {
  case "$1" in
    claude-code)
      command -v claude >/dev/null 2>&1 &&
        claude plugin list 2>/dev/null | grep -q "pua@pua-skills" && return 0
      [ -d "$HOME/.claude/skills/pua" ] && return 0
      return 1 ;;
    codex)    [ -f "$HOME/.codex/prompts/pua.md" ] ;;
    opencode) [ -e "$HOME/.config/opencode/skills/pua" ] ;;
    pi)       [ -d "$HOME/.pi/agent/extensions/pua" ] ;;
    omp)      [ -d "$HOME/.omp/agent/extensions/pua" ] ;;
    minimax)  [ -d "$SHARED/pua" ] ;;
    *)
      for _d in $(agent_skills_dirs "$1"); do
        [ -L "$_d/pua" ] && return 0
      done
      return 1 ;;
  esac
}

agent_install_state() {
  if agent_installed "$1"; then
    case "$1" in
      claude-code) echo "已安装 · plugin" ;;
      codex)       echo "已安装 · 提示词" ;;
      opencode)    echo "已安装 · 软链" ;;
      pi|omp)      echo "已安装 · 扩展" ;;
      minimax)     echo "已安装 · 直读" ;;
      trae-cn|antigravity|qoder-cn|workbuddy) echo "已安装 · 软链" ;;
    esac
  elif agent_detected "$1"; then
    echo "未安装"
  else
    echo "未检测到"
  fi
}

# ---------------------------------------------------------------- 源码
repo_version() {
  [ -f "$SRC/plugin.json" ] || { echo "unknown"; return 0; }
  grep -m1 '"version"' "$SRC/plugin.json" | sed 's/.*: *"//; s/".*//'
}

ensure_source() {
  if [ -f "$SRC/plugin.json" ]; then return 0; fi
  step "本地无源码，正在下载 $(repo_version_url_hint)"
  download_source || die "下载失败，请检查网络或手动解压到 $SRC"
}

repo_version_url_hint() { echo "$PUA_ARCHIVE"; }

download_source() {
  command -v curl >/dev/null 2>&1 || { err "需要 curl"; return 1; }
  _tmp=$(mktemp -d "${TMPDIR:-/tmp}/pua.XXXXXX")
  if ! curl -fsSL "$PUA_ARCHIVE" -o "$_tmp/pua.tar.gz"; then
    rm -rf "$_tmp"; return 1
  fi
  tar -xzf "$_tmp/pua.tar.gz" -C "$_tmp" || { rm -rf "$_tmp"; return 1; }
  _root=""
  for d in "$_tmp"/*/; do
    [ -f "$d/plugin.json" ] && _root="$d" && break
  done
  [ -n "$_root" ] || { rm -rf "$_tmp"; return 1; }
  mkdir -p "$(dirname "$SRC")"
  rm -rf "$SRC"
  mv "$_root" "$SRC"
  rm -rf "$_tmp"
  ok "源码已就位：$SRC"
}

update_source() {
  step "更新源码"
  if [ -d "$SRC/.git" ]; then
    git -C "$SRC" fetch --depth 1 origin main >/dev/null 2>&1 || true
    if git -C "$SRC" pull --ff-only origin main >/dev/null 2>&1; then
      ok "git pull 完成：$(repo_version)"
      return 0
    fi
    warn "git 更新失败，回退到分发包"
  fi
  if download_source; then
    ok "源码已更新：$(repo_version)"
  else
    warn "拉取最新源码失败，继续用本地副本：$SRC"
  fi
}

# ---------------------------------------------------------------- 共享目录
copy_shared_skills() {
  [ -d "$SRC/codex" ] || die "源码不完整：缺少 codex/ 目录"
  mkdir -p "$SHARED"
  _n=0
  for d in "$SRC"/codex/pua*; do
    [ -d "$d" ] || continue
    _name=$(basename "$d")
    rm -rf "$SHARED/$_name"
    cp -R "$d" "$SHARED/$_name"
    _n=$((_n+1))
  done
  ok "共享技能已同步：${SHARED}（$_n 个，codex 版）"
}

# 把共享目录里的 pua* 软链到某 agent 的 skills 目录
link_from_shared() {
  _dst="$1"
  mkdir -p "$_dst"
  _k=0
  for d in "$SHARED"/pua*; do
    [ -d "$d" ] || continue
    _name=$(basename "$d")
    rm -rf "$_dst/$_name"
    ln -s "$d" "$_dst/$_name"
    _k=$((_k+1))
  done
  echo "  ${_k} 条软链 → $_dst"
}

# 清掉某 agent skills 目录里的 pua* 软链（只动软链）
drop_links() {
  _dst="$1"
  [ -d "$_dst" ] || return 0
  _k=0
  for l in "$_dst"/pua*; do
    [ -L "$l" ] || continue
    rm -f "$l"; _k=$((_k+1))
  done
  [ "$_k" -gt 0 ] && echo "  清理 $_k 条旧软链"
  return 0
}

# ---------------------------------------------------------------- 各 agent 安装
install_claude_code() {
  if ! command -v claude >/dev/null 2>&1; then
    warn "未找到 claude CLI，退化为 skills 直读（没有 /pua:* 命令和 hooks）"
    link_from_shared "$HOME/.claude/skills"
    return 0
  fi
  claude plugin marketplace add "$SRC" >/dev/null 2>&1 || true
  if claude plugin install pua@pua-skills -y --json >/dev/null 2>&1; then
    ok "Claude Code：plugin pua@pua-skills 已装（$(repo_version)）"
  else
    warn "plugin 安装失败，检查 claude plugin list"
  fi
  # 旧的手工技能目录会和 plugin 重复
  [ -L "$HOME/.claude/skills/pua" ] && rm -f "$HOME/.claude/skills/pua"
  return 0
}

install_codex() {
  mkdir -p "$HOME/.codex/prompts"
  ln -sfn "$SRC/commands/pua.md" "$HOME/.codex/prompts/pua.md"
  drop_links "$HOME/.codex/skills"
  ok "Codex：直读共享目录 + /prompts:pua"
}

install_opencode() {
  mkdir -p "$HOME/.config/opencode/command"
  ln -sfn "$SRC/commands/pua.md" "$HOME/.config/opencode/command/pua.md"
  link_from_shared "$HOME/.config/opencode/skills"
  ok "opencode：软链到 skills（实测不读共享目录）+ /pua 命令"
}

install_pi() {
  mkdir -p "$HOME/.pi/agent/extensions"
  rm -rf "$HOME/.pi/agent/extensions/pua"
  cp -R "$SRC/pi/pua" "$HOME/.pi/agent/extensions/pua"
  drop_links "$HOME/.pi/agent/skills"
  ok "pi：直读共享目录 + /pua-on /pua-off /pua-status /pua-reset"
}

install_omp() {
  mkdir -p "$HOME/.omp/agent/extensions"
  rm -rf "$HOME/.omp/agent/extensions/pua"
  cp -R "$SRC/pi/pua" "$HOME/.omp/agent/extensions/pua"
  drop_links "$HOME/.omp/agent/skills"
  ok "OMP：直读共享目录（已实测）+ 扩展"
}

install_minimax() {
  drop_links "$HOME/.minimax/skills"
  ok "MiniMax Code：直读共享目录（已实测，无需安装文件）"
}

# 四个社区 agent：统一按“共享目录 → 各自 skills 目录软链 20 个技能”处理，
# 不走各家官方安装包（Trae 的 .trae/skills 变体、Antigravity 的单文件都不用了）。
install_shared_links() {
  _id="$1"
  for _d in $(agent_skills_dirs "$_id"); do
    link_from_shared "$_d"
  done
  # 清掉历史目录里的同名软链，避免同一技能被读两次
  for _s in $(agent_stale_dirs "$_id"); do
    drop_links "$_s"
  done
  ok "$(agent_label "$_id")：已软链 $(ls -d "$SHARED"/pua* 2>/dev/null | wc -l | tr -d ' ') 个 pua* 技能"
}

do_install_agent() {
  case "$1" in
    claude-code) install_claude_code ;;
    codex)       install_codex ;;
    opencode)    install_opencode ;;
    pi)          install_pi ;;
    omp)         install_omp ;;
    minimax)     install_minimax ;;
    trae-cn|antigravity|qoder-cn|workbuddy) install_shared_links "$1" ;;
  esac
}

# ---------------------------------------------------------------- 各 agent 卸载
uninstall_claude_code() {
  if command -v claude >/dev/null 2>&1 &&
     claude plugin list 2>/dev/null | grep -q "pua@pua-skills"; then
    claude plugin uninstall pua@pua-skills -y >/dev/null 2>&1 || \
      claude plugin uninstall pua@pua-skills >/dev/null 2>&1 || true
  fi
  for l in "$HOME/.claude/skills"/pua*; do
    [ -L "$l" ] && rm -f "$l"
  done
  ok "Claude Code：plugin 与直读软链已移除"
}

uninstall_codex() {
  rm -f "$HOME/.codex/prompts/pua.md"
  ok "Codex：/prompts:pua 已移除"
}

uninstall_opencode() {
  rm -f "$HOME/.config/opencode/command/pua.md"
  drop_links "$HOME/.config/opencode/skills"
  ok "opencode：软链与 /pua 命令已移除"
}

uninstall_pi() {
  mkdir -p "$HOME/.pi/agent/extensions"
  rm -rf "$HOME/.pi/agent/extensions/pua"
  ok "pi：扩展已移除"
}

uninstall_omp() {
  mkdir -p "$HOME/.omp/agent/extensions"
  rm -rf "$HOME/.omp/agent/extensions/pua"
  drop_links "$HOME/.omp/agent/skills"
  ok "OMP：扩展与软链已移除"
}

uninstall_minimax() {
  # 实测 MiniMax Code 直读 ~/.agents/skills，本身无安装文件；仅清理历史遗留软链
  drop_links "$HOME/.minimax/skills"
  ok "MiniMax Code：无安装文件（仅清理历史软链）"
}

do_uninstall_agent() {
  case "$1" in
    claude-code) uninstall_claude_code ;;
    codex)       uninstall_codex ;;
    opencode)    uninstall_opencode ;;
    pi)          uninstall_pi ;;
    omp)         uninstall_omp ;;
    minimax)     uninstall_minimax ;;
    trae-cn|antigravity|qoder-cn|workbuddy)
      for _d in $(agent_skills_dirs "$1"); do
        drop_links "$_d"
      done
      for _s in $(agent_stale_dirs "$1"); do
        drop_links "$_s"
      done
      ok "$(agent_label "$1")：pua* 软链已移除（目录与其它技能保留）" ;;
  esac
}

# ---------------------------------------------------------------- 状态
write_state() {
  mkdir -p "$STATE_DIR"
  {
    echo "PUA_VERSION=$(repo_version)"
    echo "PUA_AGENTS=\"$1\""
    echo "PUA_SOURCE=\"$SRC\""
    echo "PUA_UPDATED_AT=$(date '+%Y-%m-%d %H:%M:%S')"
  } > "$STATE_FILE"
}

detected_agents() {
  _out=""
  for id in $AGENT_IDS; do
    agent_detected "$id" && _out="$_out $id"
  done
  echo "${_out# }"
}

installed_agents() {
  _out=""
  for id in $AGENT_IDS; do
    agent_installed "$id" && _out="$_out $id"
  done
  echo "${_out# }"
}

show_status() {
  log ""
  log "pua 技能状态"
  log "──────────────────────────────────────────────"
  if [ -f "$SRC/plugin.json" ]; then
    log "源码：${SRC}（$(repo_version)）"
  else
    log "源码：未下载"
  fi
  if [ -d "$SHARED/pua" ]; then
    log "共享目录：${SHARED}（$(ls -d "$SHARED"/pua* 2>/dev/null | wc -l | tr -d ' ') 个技能）"
  else
    log "共享目录：未安装"
  fi
  log ""
  _i=0
  for id in $AGENT_IDS; do
    _i=$((_i+1))
    printf '  [%s] %s —— %s\n' "$_i" "$(agent_label "$id")" "$(agent_install_state "$id")"
    printf '      %s\n' "$(agent_mode_desc "$id")"
  done
  log ""
}

# ---------------------------------------------------------------- 选择 agent（TUI）
TUI_CUR=1
TUI_LINES=0
CHECKED=""
TUI_N=0
TUI_PRESELECT=""
TUI_HINT=""

# 读一个按键，把结果放进 _K：up / down / space / enter / all / quit / other
tui_key() {
  _K=""
  IFS= read -rsn1 _K <&"$INPUT_FD" || return 1
  if [ "$_K" = "$(printf '\033')" ]; then
    IFS= read -rsn1 _K2 <&"$INPUT_FD" || return 0
    IFS= read -rsn1 _K3 <&"$INPUT_FD" || return 0
    case "$_K2$_K3" in
      '[A')   _K=up ;;
      '[B')   _K=down ;;
      '[H')   _K=home ;;
      '[F')   _K=end ;;
      *)      _K=other ;;
    esac
    return 0
  fi
  case "$_K" in
    ' ') _K=space ;;
    '')  _K=enter ;;
    a|A) _K=all ;;
    q|Q) _K=quit ;;
    k|K) _K=up ;;
    j|J) _K=down ;;
  esac
  return 0
}

# 先把每行的状态算好缓存起来，避免每次重绘都去调 claude plugin list
tui_prepare() {
  _i=0
  for _id in $AGENT_IDS; do
    _i=$((_i+1))
    _s=$(agent_install_state "$_id")
    eval "_st${_i}=\"\$_s\""
  done
  TUI_N=$_i
  CHECKED=""
  for _id in $TUI_PRESELECT; do
    case " $CHECKED " in *" $_id "*) ;; *) CHECKED="$CHECKED $_id" ;; esac
  done
  CHECKED="${CHECKED# }"
  TUI_CUR=1
  TUI_LINES=0
}

tui_draw() {
  if [ "$TUI_LINES" -gt 0 ]; then
    printf '\033[%dA' "$TUI_LINES"
  fi
  _i=0
  for _id in $AGENT_IDS; do
    _i=$((_i+1))
    _ptr='  '
    [ "$_i" = "$TUI_CUR" ] && _ptr=$'\033[36m❯\033[0m '
    case " $CHECKED " in
      *" $_id "*) _box=$'\033[32m◉\033[0m' ;;
      *)          _box=$'\033[90m○\033[0m' ;;
    esac
    eval "_s=\$_st${_i}"
    printf '\r\033[2K %s%s %s\n' "$_ptr" "$_box" "$(agent_label "$_id") · $_s"
  done
  TUI_LINES=$_i
}

tui_toggle() {
  _i=0; _id=""
  for _x in $AGENT_IDS; do
    _i=$((_i+1))
    [ "$_i" = "$TUI_CUR" ] && _id="$_x"
  done
  _new=""
  for _y in $CHECKED; do
    [ "$_y" = "$_id" ] || _new="$_new $_y"
  done
  _new="${_new# }"
  if [ "$_new" = "$CHECKED" ]; then
    CHECKED="$_new $_id"; CHECKED="${CHECKED# }"
  else
    CHECKED="$_new"
  fi
}

# 交互式多选：↑↓ 移动、空格 勾选、a 全选/清空、回车 确认、q 放弃
tui_select() {
  tui_prepare
  log ""
  log "  $TUI_HINT"
  log "  $(printf '\033[90m')↑↓ 移动 · 空格 选择/取消 · a 全选/清空 · 回车 确认 · q 放弃$(printf '\033[0m')"
  tui_draw
  while :; do
    tui_key || return 1
    case "$_K" in
      up)    TUI_CUR=$((TUI_CUR-1)); [ "$TUI_CUR" -lt 1 ] && TUI_CUR=$TUI_N ;;
      down)  TUI_CUR=$((TUI_CUR+1)); [ "$TUI_CUR" -gt "$TUI_N" ] && TUI_CUR=1 ;;
      home)  TUI_CUR=1 ;;
      end)   TUI_CUR=$TUI_N ;;
      space) tui_toggle ;;
      all)
        _c=0; for _z in $CHECKED; do _c=$((_c+1)); done
        if [ "$_c" -ge "$TUI_N" ]; then CHECKED=""; else CHECKED="$AGENT_IDS"; fi ;;
      quit)  return 1 ;;
      enter) break ;;
    esac
    tui_draw
  done
  # 按注册表顺序输出，保证状态文件里的顺序稳定
  SELECTED=""
  for _id in $AGENT_IDS; do
    case " $CHECKED " in *" $_id "*) SELECTED="$SELECTED $_id" ;; esac
  done
  SELECTED="${SELECTED# }"
  [ -n "$SELECTED" ]
}

# select_agents <action:install|upgrade|uninstall>
select_agents() {
  _act="$1"
  if [ -n "$AGENTS_SPEC" ]; then
    case "$AGENTS_SPEC" in
      all)      SELECTED="$AGENT_IDS" ;;
      detected) SELECTED="$(detected_agents)" ;;
      *)        SELECTED=$(echo "$AGENTS_SPEC" | tr ',' ' ') ;;
    esac
    for id in $SELECTED; do
      _known=0
      for k in $AGENT_IDS; do [ "$k" = "$id" ] && _known=1; done
      [ "$_known" = "1" ] || die "未知 agent：${id}（可用：${AGENT_IDS}）"
    done
    return 0
  fi

  # 默认值：安装=已检测到且未装；升级/卸载=已装
  _default=""
  for id in $AGENT_IDS; do
    case "$_act" in
      install)   agent_detected "$id" && ! agent_installed "$id" && _default="$_default $id" ;;
      upgrade|uninstall) agent_installed "$id" && _default="$_default $id" ;;
    esac
  done
  _default="${_default# }"
  [ -z "$_default" ] && [ "$_act" = "install" ] && _default="$(detected_agents)"

  # --yes：直接用默认值，不交互
  if [ "$ASSUME_YES" = "1" ]; then
    SELECTED="$_default"
    [ -n "$SELECTED" ] || die "没有可处理的 agent"
    return 0
  fi

  case "$_act" in
    install)   TUI_HINT="选择要安装的 agent（空格勾选，可多选；已装的可配合 --force 重装）" ;;
    upgrade)   TUI_HINT="选择要升级的 agent" ;;
    uninstall) TUI_HINT="选择要卸载的 agent" ;;
  esac
  TUI_PRESELECT="$_default"

  if [ -t "$INPUT_FD" ] || [ "${PUA_TUI:-0}" = "1" ]; then
    tui_select || die "已取消（没有做任何修改）"
    return 0
  fi

  # 非 TTY 回退：数字序号输入
  show_status
  log "请选择 agent（序号，逗号分隔；a=全部；回车=默认 ${_default}）"
  read_line _sel "" "$_default"
  case "$_sel" in
    a|A|all) SELECTED="$AGENT_IDS"; return 0 ;;
  esac
  SELECTED=""
  for tok in $(echo "$_sel" | tr ',' ' '); do
    case "$tok" in
      ''|*[!0-9]*) die "无效输入：$tok" ;;
    esac
    _i=0; _pick=""
    for id in $AGENT_IDS; do
      _i=$((_i+1)); [ "$_i" = "$tok" ] && _pick="$id"
    done
    [ -n "$_pick" ] || die "序号越界：$tok"
    case " $SELECTED " in *" $_pick "*) ;; *) SELECTED="$SELECTED $_pick" ;; esac
  done
  SELECTED="${SELECTED# }"
  [ -n "$SELECTED" ] || die "没有选择任何 agent"
}

# ---------------------------------------------------------------- 三个动作
action_install() {
  step "安装 pua 技能"
  ensure_source
  copy_shared_skills
  select_agents install

  for id in $SELECTED; do
    if agent_installed "$id" && [ "$FORCE" != "1" ]; then
      if [ "$id" = "minimax" ]; then
        log "  MiniMax Code 直读共享目录，无需额外安装文件"
      else
        log "  $(agent_label "$id") 已安装，跳过（--force 可强制重装）"
      fi
      continue
    fi
    do_install_agent "$id"
  done

  write_state "$(installed_agents)"
  log ""
  ok "安装完成，重启对应 Agent 生效。"
  case " $(installed_agents) " in
    *" claude-code "*) log "  Claude Code：/pua:pua /pua:p7 /pua:p9 /pua:p10 /pua:on /pua:off /pua:flavor ..." ;;
  esac
  log '  其它 agent：$pua、$pua-on、$pua-p9、$pua-flavor ...'
}

action_upgrade() {
  step "升级 pua 技能"
  ensure_source
  update_source
  copy_shared_skills
  if [ -z "$AGENTS_SPEC" ]; then
    AGENTS_SPEC="$(installed_agents)"
    [ -z "$AGENTS_SPEC" ] && AGENTS_SPEC="$(detected_agents)"
  fi
  select_agents upgrade

  for id in $SELECTED; do
    case "$id" in
      claude-code)
        if command -v claude >/dev/null 2>&1; then
          claude plugin marketplace update pua-skills >/dev/null 2>&1 || true
          claude plugin update pua@pua-skills >/dev/null 2>&1 || \
            claude plugin install pua@pua-skills -y --json >/dev/null 2>&1 || true
          ok "Claude Code：plugin 已更新到 $(repo_version)"
        else
          link_from_shared "$HOME/.claude/skills"; ok "Claude Code：直读软链已刷新"
        fi ;;
      *) do_install_agent "$id" ;;
    esac
  done
  write_state "$(installed_agents)"
  log ""
  ok "升级完成（$(repo_version)）。重启对应 Agent 生效。"
}

action_uninstall() {
  step "卸载 pua 技能"
  if [ -z "$AGENTS_SPEC" ]; then
    _inst="$(installed_agents)"
    [ -z "$_inst" ] && { warn "没有检测到已安装的 agent"; return 0; }
  fi
  select_agents uninstall

  for id in $SELECTED; do
    do_uninstall_agent "$id"
  done

  if [ "$PURGE" != "1" ] && [ "$ASSUME_YES" != "1" ]; then
    if ask_yes_no "是否同时删除共享目录 $SHARED/pua* ？" n; then PURGE=1; fi
  fi
  if [ "$PURGE" = "1" ]; then
    rm -rf "$SHARED"/pua*
    ok "共享技能已删除"
    if [ "$ASSUME_YES" != "1" ]; then
      if ask_yes_no "是否同时删除本地源码 $SRC ？" n; then rm -rf "$SRC"; ok "源码已删除"; fi
    fi
  fi
  rm -f "$STATE_FILE"
  log ""
  ok "卸载完成。"
}

# ---------------------------------------------------------------- 参数
ACTION=""
for arg in "$@"; do
  case "$arg" in
    install|upgrade|uninstall|status) ACTION="$arg" ;;
    --yes|-y)     ASSUME_YES=1 ;;
    --force|-f)   FORCE=1 ;;
    --purge)      PURGE=1 ;;
    --agents=*)   AGENTS_SPEC="${arg#--agents=}" ;;
    --source=*)   SRC="${arg#--source=}" ;;
    --repo=*)     PUA_REPO="${arg#--repo=}" ;;
    -h|--help)    sed -n '2,26p' "$0" 2>/dev/null || true; exit 0 ;;
    *)            die "未知参数：${arg}（-h 查看用法）" ;;
  esac
done

# ---------------------------------------------------------------- 主流程
if [ -z "$ACTION" ]; then
  log ""
  log "pua 技能安装器  ·  共享目录 $SHARED"
  log "──────────────────────────────────────────────"
  log "  1) 安装 / 补装"
  log "  2) 升级（从 GitHub 拉最新）"
  log "  3) 卸载"
  log "  4) 查看状态"
  log "  0) 退出"
  read_line _choice "请选择" "1"
  case "$_choice" in
    1) ACTION="install" ;;
    2) ACTION="upgrade" ;;
    3) ACTION="uninstall" ;;
    4) ACTION="status" ;;
    0|q|Q) exit 0 ;;
    *) die "无效选择：$_choice" ;;
  esac
fi

case "$ACTION" in
  install)   action_install ;;
  upgrade)   action_upgrade ;;
  uninstall) action_uninstall ;;
  status)    show_status ;;
esac