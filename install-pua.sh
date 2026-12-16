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
#   --purge                      卸载时连 ~/.agents/skills/pua* 与本地源码一起删（仅全量卸载生效）
#   --dry-run                    只打印将要执行的改动，不落盘任何文件
#   --source=<dir>               指定本地 pua 仓库根目录（跳过下载）
#
# 技能真源统一放在 ~/.agents/skills（公共全局目录）。13 款 agent 中有 10 款原生
# 扫描该目录，对它们不写入任何技能文件：
#
#   直读公共目录（10 款，均不写技能文件）
#     minimax、antigravity、trae-cn、trae、qoder-cn、qoder   无附加物
#     opencode                                               额外保留 /pua 命令文件
#     codex                                                  额外写 ~/.codex/prompts/pua.md
#     pi / omp                                               额外写扩展
#   不读公共目录（3 款）
#     claude-code   → plugin（只认 claude CLI，缺 CLI 时告警并跳过）
#     workbuddy     → 软链到 ~/.workbuddy/skills
#     workbuddy-ai  → 软链到 ~/.workbuddy-ai/skills
#
# 检测口径：只认 PATH 中的可执行文件与已安装的应用程序，配置目录不算安装证据。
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
PURGE_EXPLICIT=0
DRY_RUN=0
AGENTS_SPEC=""
ACTION=""

# ---------------------------------------------------------------- 变更原语
# 所有会动文件系统的操作都走这里：预览模式只打印计划，一个字节都不落盘。
plan() { log "  [预览] $*"; }

do_mkdir()  {
  [ -d "$1" ] && return 0
  if [ "$DRY_RUN" = "1" ]; then plan "创建目录 $1"; else mkdir -p "$1"; fi
}
do_ln()     { if [ "$DRY_RUN" = "1" ]; then plan "软链 $1 -> $2"; else ln -s "$2" "$1"; fi; }
do_ln_force() { if [ "$DRY_RUN" = "1" ]; then plan "软链(覆盖) $1 -> $2"; else ln -sfn "$2" "$1"; fi; }
do_rm()     { if [ "$DRY_RUN" = "1" ]; then plan "删除 $1"; else rm -f "$1"; fi; }
do_rmtree() { if [ "$DRY_RUN" = "1" ]; then plan "删除 $1"; else rm -rf "$1"; fi; }
do_cp()     { if [ "$DRY_RUN" = "1" ]; then plan "写入 $2"; else cp "$1" "$2"; fi; }
do_cpr()    { if [ "$DRY_RUN" = "1" ]; then plan "复制目录 $1 -> $2"; else cp -R "$1" "$2"; fi; }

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
    printf -v "$_var" '%s' "$_def"
    return 0
  fi
  if [ -n "$_def" ]; then
    printf '%s [%s]: ' "$_prompt" "$_def"
  else
    printf '%s: ' "$_prompt"
  fi
  IFS= read -r _ans <&"$INPUT_FD" || _ans=""
  [ -z "$_ans" ] && _ans="$_def"
  # 用 printf -v 做间接赋值：eval 会把变量值再解析一遍，
  # 一旦将来有人改掉这里的引号或反斜杠，$(...) 和 "; cmd; " 就能执行。
  printf -v "$_var" '%s' "$_ans"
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
# 每行一条记录，字段用 | 分隔，列表型字段内部用逗号分隔（App 名含空格，不能按空格切）：
#   1 id  2 label  3 detectClis  4 detectMacApps  5 universal
#   6 privateSkillsDir  7 extraArtifacts  8 legacyDirs
# universal=yes 表示该 agent 原生扫描 ~/.agents/skills，不写任何技能文件。
# privateSkillsDir 与 legacyDirs 都是相对家目录的路径。
# legacyDirs 是历史版本写过、现在只清不写的私有技能目录。
AGENT_RECORDS="
claude-code|Claude Code|claude||no||plugin|.claude/skills
codex|Codex|codex||yes||prompts|.codex/skills
opencode|opencode|opencode||yes||command|.config/opencode/skills
pi|pi|pi||yes||extension|.pi/agent/skills
omp|OMP (Oh My Pi)|omp||yes||extension|.omp/agent/skills
minimax|MiniMax Code|mcode,mcode-tools||yes|||.minimax/skills
trae-cn|Trae CN|trae|Trae CN|yes|||.trae-cn/skills
trae|Trae||Trae|yes|||.trae/skills
antigravity|Antigravity CLI|agy|Antigravity|yes|||.gemini/config/skills,.gemini/skills,.gemini/antigravity/skills
qoder-cn|Qoder CN|qoder|Qoder CN|yes|||.qoder-cn/skills
qoder|Qoder||Qoder|yes|||.qoder/skills
workbuddy|WorkBuddy|workbuddy|WorkBuddy|no|.workbuddy/skills||
workbuddy-ai|WorkBuddy AI||WorkBuddy AI|no|.workbuddy-ai/skills||
"

# 启动时一次性展开成 shell 变量，避免运行期反复 fork
AGENT_COUNT=0
while IFS='|' read -r _f_id _f_label _f_clis _f_apps _f_uni _f_priv _f_extra _f_legacy; do
  [ -n "$_f_id" ] || continue
  AGENT_COUNT=$((AGENT_COUNT+1))
  printf -v "A_ID_$AGENT_COUNT"    '%s' "$_f_id"
  printf -v "A_LABEL_$AGENT_COUNT" '%s' "$_f_label"
  printf -v "A_CLIS_$AGENT_COUNT"  '%s' "$_f_clis"
  printf -v "A_APPS_$AGENT_COUNT"  '%s' "$_f_apps"
  printf -v "A_UNI_$AGENT_COUNT"   '%s' "$_f_uni"
  printf -v "A_PRIV_$AGENT_COUNT"  '%s' "$_f_priv"
  printf -v "A_EXTRA_$AGENT_COUNT" '%s' "$_f_extra"
  printf -v "A_LEGACY_$AGENT_COUNT" '%s' "$_f_legacy"
done <<EOF
$AGENT_RECORDS
EOF

AGENT_IDS=""
_ai=1
while [ "$_ai" -le "$AGENT_COUNT" ]; do
  _av_ref="A_ID_$_ai"
  _av="${!_av_ref}"
  AGENT_IDS="$AGENT_IDS $_av"
  _ai=$((_ai+1))
done
AGENT_IDS="${AGENT_IDS# }"

# 定位 agent 序号，结果放进 AGENT_IDX；未知 id 返回非 0
AGENT_IDX=""
agent_index() {
  _ix=1
  while [ "$_ix" -le "$AGENT_COUNT" ]; do
    _iv_ref="A_ID_$_ix"
    _iv="${!_iv_ref}"
    if [ "$_iv" = "$1" ]; then AGENT_IDX="$_ix"; return 0; fi
    _ix=$((_ix+1))
  done
  AGENT_IDX=""
  return 1
}

agent_known() { agent_index "$1"; }

# agent_field <id> <ID|LABEL|CLIS|APPS|UNI|PRIV|EXTRA|LEGACY>
agent_field() {
  agent_index "$1" || return 1
  _af_ref="A_$2_$AGENT_IDX"
  printf '%s' "${!_af_ref}"
}

agent_label()        { agent_field "$1" LABEL; }
agent_cli_list()     { agent_field "$1" CLIS; }
agent_app_list()     { agent_field "$1" APPS; }
agent_private_dir()  { agent_field "$1" PRIV; }
agent_extra_list()   { agent_field "$1" EXTRA; }
agent_legacy_list()  { agent_field "$1" LEGACY; }
agent_is_universal() { [ "$(agent_field "$1" UNI)" = "yes" ]; }

# 附加落盘物的人话描述
extra_desc() {
  case "$1" in
    prompts)   printf '%s' "提示词 /prompts:pua" ;;
    command)   printf '%s' "/pua 命令" ;;
    extension) printf '%s' "扩展" ;;
    plugin)    printf '%s' "plugin（/pua:* 命令 + hooks + subagent）" ;;
    *)         printf '%s' "$1" ;;
  esac
}

# 该 agent 是否需要写文件（有附加落盘物或私有技能目录）。
# 直读且无附加物的 agent 一个字节都不写，列出但不可勾选。
agent_writes_files() {
  if [ -n "$(agent_extra_list "$1")" ]; then return 0; fi
  if [ -n "$(agent_private_dir "$1")" ]; then return 0; fi
  return 1
}

# 安装形态说明（由注册表字段推导，不写死 agent id）
agent_mode_desc() {
  _md_id="$1"
  _md_extra=$(agent_extra_list "$_md_id")
  _md_priv=$(agent_private_dir "$_md_id")

  if ! agent_is_universal "$_md_id"; then
    if [ -n "$_md_priv" ]; then
      printf '软链到 ~/%s' "$_md_priv"
      [ -n "$_md_extra" ] && printf ' + %s' "$(extra_desc "${_md_extra%%,*}")"
      return 0
    fi
    if [ -n "$_md_extra" ]; then
      printf '%s' "$(extra_desc "${_md_extra%%,*}")"
      return 0
    fi
    printf '%s' "不读共享目录"
    return 0
  fi

  if [ -n "$_md_extra" ]; then
    printf '直读共享目录 + %s' "$(extra_desc "${_md_extra%%,*}")"
    return 0
  fi
  printf '%s' "直读共享目录（无需安装文件）"
}

# 附加落盘物的固定落点（每种附加物只对应一款 agent）
extra_target_path() {
  case "$1" in
    prompts) printf '%s' "$HOME/.codex/prompts/pua.md" ;;
    command) printf '%s' "$HOME/.config/opencode/command/pua.md" ;;
    *)       return 1 ;;
  esac
}

extension_dir() { printf '%s' "$HOME/.$1/agent/extensions/pua"; }

# 私有技能目录里是否存在指向真源的托管软链（扫目录，不依赖源码里的技能名列表）
private_dir_has_managed_link() {
  _pd_dir="$HOME/$1"
  [ -d "$_pd_dir" ] || return 1
  # 整目录软链不能按条目判定，否则会穿透到真源
  if [ -L "$_pd_dir" ]; then return 1; fi
  for _pd_entry in "$_pd_dir"/pua*; do
    [ -L "$_pd_entry" ] || continue
    case "$(readlink "$_pd_entry")" in
      "$SHARED"/*) return 0 ;;
    esac
  done
  return 1
}

# 附加落盘物是否由安装器建立（不是用户自建的同名文件/目录）
extra_is_managed() {
  _em_kind="$1"; _em_id="$2"
  case "$_em_kind" in
    prompts|command)
      _em_p=$(extra_target_path "$_em_kind")
      if [ -L "$_em_p" ] && [ "$(readlink "$_em_p")" = "$SRC/commands/pua.md" ]; then
        return 0
      fi
      return 1 ;;
    extension)
      _em_d=$(extension_dir "$_em_id")
      [ -d "$_em_d" ] || return 1
      # 源码不在了就没法比对，保守当作已存在：宁可少报残留，也不能把它误判成无残留
      [ -d "$SRC/pi/pua" ] || return 0
      if diff -rq "$SRC/pi/pua" "$_em_d" >/dev/null 2>&1; then return 0; fi
      return 1 ;;
    plugin)
      if claude_cli_available && claude plugin list 2>/dev/null | grep -q "pua@pua-skills"; then
        return 0
      fi
      return 1 ;;
  esac
  return 1
}

# pua 资产是否已就位（只看资产，不看工具装没装）。
# 真源、私有软链、附加落盘物必须全部到位才算就位，
# 否则直读 agent 会在共享目录同步后被误判为已安装，附加物永远装不上。
agent_wired() {
  _aw_id="$1"
  [ -d "$SHARED/pua" ] || return 1

  _aw_priv=$(agent_private_dir "$_aw_id")
  if [ -n "$_aw_priv" ]; then
    private_dir_has_managed_link "$_aw_priv" || return 1
  fi

  _aw_list=$(agent_extra_list "$_aw_id")
  while [ -n "$_aw_list" ]; do
    case "$_aw_list" in
      *,*) _aw_kind="${_aw_list%%,*}"; _aw_list="${_aw_list#*,}" ;;
      *)   _aw_kind="$_aw_list"; _aw_list="" ;;
    esac
    extra_is_managed "$_aw_kind" "$_aw_id" || return 1
  done
  return 0
}

# 该 agent 是否已装 pua：工具装了且资产就位
agent_installed() {
  agent_detected "$1" && agent_wired "$1"
}

# 检测：只认 PATH 里的可执行文件与已安装的应用程序。
# 配置目录不算安装证据——卸载残留、以及本脚本自己写文件时创建的目录都会被误判。
agent_detected() {
  _ad_list=$(agent_cli_list "$1")
  while [ -n "$_ad_list" ]; do
    case "$_ad_list" in
      *,*) _ad_item="${_ad_list%%,*}"; _ad_list="${_ad_list#*,}" ;;
      *)   _ad_item="$_ad_list"; _ad_list="" ;;
    esac
    [ -n "$_ad_item" ] || continue
    if command -v "$_ad_item" >/dev/null 2>&1; then return 0; fi
  done

  _ad_list=$(agent_app_list "$1")
  while [ -n "$_ad_list" ]; do
    case "$_ad_list" in
      *,*) _ad_item="${_ad_list%%,*}"; _ad_list="${_ad_list#*,}" ;;
      *)   _ad_item="$_ad_list"; _ad_list="" ;;
    esac
    [ -n "$_ad_item" ] || continue
    if [ -d "/Applications/$_ad_item.app" ] || [ -d "$HOME/Applications/$_ad_item.app" ]; then
      return 0
    fi
  done
  return 1
}

# claude-code 只认 CLI：缺 claude 时无论是否被点名都跳过，不写任何文件
claude_cli_available() { command -v claude >/dev/null 2>&1; }

# 该 agent 是否有自己专属的 pua 资产（私有技能软链或附加落盘物）。
# 直读且无附加物的 agent 没有专属资产——共享目录是大家共用的，不算它的残留。
# 私有目录的判定不依赖本地源码：源码缺失时也不能把有软链的 agent 误判为无残留。
agent_own_assets() {
  _oa_id="$1"
  _oa_priv=$(agent_private_dir "$_oa_id")
  if [ -n "$_oa_priv" ]; then
    if private_dir_has_managed_link "$_oa_priv"; then return 0; fi
  fi
  _oa_list=$(agent_extra_list "$_oa_id")
  while [ -n "$_oa_list" ]; do
    case "$_oa_list" in
      *,*) _oa_kind="${_oa_list%%,*}"; _oa_list="${_oa_list#*,}" ;;
      *)   _oa_kind="$_oa_list"; _oa_list="" ;;
    esac
    if extra_is_managed "$_oa_kind" "$_oa_id"; then return 0; fi
  done
  return 1
}

# 状态：区分「未检测到」「已检测到但未安装」「已接入」三种。
# 未检测到但有专属资产时标为有残留——只告警，不自动删。
agent_install_state() {
  _as_id="$1"
  if agent_detected "$_as_id"; then
    if agent_wired "$_as_id"; then
      printf '%s' "已接入"
    else
      printf '%s' "未安装"
    fi
    return 0
  fi
  if agent_own_assets "$_as_id"; then
    printf '%s' "未检测到 · 有残留"
  else
    printf '%s' "未检测到"
  fi
}

# 附加落盘物里已断链的软链（软链在、目标不在）
broken_extra_links() {
  _be_list=$(agent_extra_list "$1")
  while [ -n "$_be_list" ]; do
    case "$_be_list" in
      *,*) _be_kind="${_be_list%%,*}"; _be_list="${_be_list#*,}" ;;
      *)   _be_kind="$_be_list"; _be_list="" ;;
    esac
    case "$_be_kind" in
      prompts|command)
        _be_p=$(extra_target_path "$_be_kind")
        if [ -L "$_be_p" ] && [ ! -e "$_be_p" ]; then
          printf '%s\n' "$_be_p"
        fi ;;
    esac
  done
  return 0
}

# ---------------------------------------------------------------- 源码
repo_version() {
  [ -f "$SRC/plugin.json" ] || { echo "unknown"; return 0; }
  grep -m1 '"version"' "$SRC/plugin.json" | sed 's/.*: *"//; s/".*//'
}

ensure_source() {
  if [ -f "$SRC/plugin.json" ]; then return 0; fi
  if [ "$DRY_RUN" = "1" ]; then
    warn "预览模式：本地无源码，跳过下载（加 --source 指向本地源码可预览同步内容）"
    return 0
  fi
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
  if [ "$DRY_RUN" = "1" ]; then
    warn "预览模式：跳过更新源码"
    return 0
  fi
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
# 源码里声明的技能清单。只在源码侧枚举，不对目标目录做前缀匹配——
# 否则用户自建的 pua-mine 之类目录会被当成技能处理。
skill_names() {
  for _sn_d in "$SRC"/codex/pua*; do
    [ -d "$_sn_d" ] || continue
    basename "$_sn_d"
  done
}

# 把一个源码技能目录同步到真源：逐文件比对，只写内容有差异的；
# 目标目录内部不再属于源码的条目会被删除，目录之外的东西一律不碰。
sync_skill_dir() {
  _sd_src="$1"; _sd_dst="$2"
  if [ -L "$_sd_dst" ]; then do_rm "$_sd_dst"; fi
  do_mkdir "$_sd_dst"

  # 类型冲突预清理：源码里是目录、目标里是文件（或反之）时，先删掉目标里的冲突条目。
  # 冲突条目位于本技能目录内部，属于受管内容；不清理的话后面 mkdir -p 会失败，
  # 在 set -e 下让整个同步中途夭折。
  ( cd "$_sd_src" && find . -mindepth 1 -print ) | while IFS= read -r _sd_rel; do
    _sd_d="$_sd_dst/$_sd_rel"
    if [ -d "$_sd_src/$_sd_rel" ]; then
      if [ -e "$_sd_d" ] && [ ! -d "$_sd_d" ]; then do_rm "$_sd_d"; fi
    else
      if [ -d "$_sd_d" ]; then do_rmtree "$_sd_d"; fi
    fi
  done

  # 写：源码里有、目标里缺失或内容不同的
  ( cd "$_sd_src" && find . -mindepth 1 -type f -print ) | while IFS= read -r _sd_rel; do
    _sd_s="$_sd_src/$_sd_rel"
    _sd_d="$_sd_dst/$_sd_rel"
    if [ -f "$_sd_d" ] && cmp -s "$_sd_s" "$_sd_d"; then
      continue
    fi
    do_mkdir "$(dirname "$_sd_d")"
    do_cp "$_sd_s" "$_sd_d"
  done

  # 删：目标里有、源码里没有的
  if [ -d "$_sd_dst" ] && [ ! -L "$_sd_dst" ]; then
    ( cd "$_sd_dst" && find . -mindepth 1 -print ) | while IFS= read -r _sd_rel; do
      if [ ! -e "$_sd_src/$_sd_rel" ]; then do_rmtree "$_sd_dst/$_sd_rel"; fi
    done
  fi
}

copy_shared_skills() {
  if [ ! -d "$SRC/codex" ]; then
    if [ "$DRY_RUN" = "1" ]; then
      warn "预览模式：源码不完整（缺少 codex/ 目录），跳过同步预览"
      return 0
    fi
    die "源码不完整：缺少 codex/ 目录"
  fi
  do_mkdir "$SHARED"
  _n=0
  for _cs_name in $(skill_names); do
    sync_skill_dir "$SRC/codex/$_cs_name" "$SHARED/$_cs_name"
    _n=$((_n+1))
  done
  if [ "$DRY_RUN" = "1" ]; then
    log "  预览：共 $_n 个技能待同步到 ${SHARED}"
  else
    ok "共享技能已同步：${SHARED}（$_n 个，codex 版）"
  fi
}

# ---------------------------------------------------------------- 私有技能软链
# 往私有技能目录里建技能软链。只替换自己建的（指向真源的软链）或空位，
# 遇到无法识别的同名条目保留并告警。
link_skills_into() {
  _ls_dst="$1"
  _ls_names=$(skill_names)
  if [ -z "$_ls_names" ]; then
    if [ "$DRY_RUN" = "1" ]; then
      warn "预览模式：无法枚举技能清单（本地源码缺失：${SRC}），跳过软链预览"
      return 0
    fi
    die "无法枚举技能清单（本地源码缺失：${SRC}），未建立任何软链"
  fi
  do_mkdir "$_ls_dst"
  _ls_ok=0; _ls_skip=0
  for _ls_name in $_ls_names; do
    _ls_link="$_ls_dst/$_ls_name"
    _ls_target="$SHARED/$_ls_name"
    if [ -e "$_ls_link" ] || [ -L "$_ls_link" ]; then
      if [ -L "$_ls_link" ] && [ "$(readlink "$_ls_link")" = "$_ls_target" ]; then
        do_rm "$_ls_link"
      else
        warn "保留 ${_ls_link}：不是指向真源的托管软链"
        _ls_skip=$((_ls_skip+1))
        continue
      fi
    fi
    do_ln "$_ls_link" "$_ls_target"
    _ls_ok=$((_ls_ok+1))
  done
  log "  ${_ls_ok} 条软链 → $_ls_dst"
  if [ "$_ls_skip" -gt 0 ]; then log "  跳过 ${_ls_skip} 个无法识别的同名条目"; fi
  return 0
}

# 移除私有技能目录里指向真源的软链；无法识别的同名条目保留并告警。
# 扫目录而不是按技能名列表：源码目录可能已经不在了，不能因此就一条都不删。
unlink_skills_from() {
  _us_dst="$1"
  [ -d "$_us_dst" ] || return 0
  # 整目录软链不能按条目清理，否则会穿透删掉真源
  if [ -L "$_us_dst" ]; then return 0; fi
  _us_n=0
  for _us_entry in "$_us_dst"/pua*; do
    if [ ! -e "$_us_entry" ] && [ ! -L "$_us_entry" ]; then continue; fi
    if [ -L "$_us_entry" ] && [ "$(readlink "$_us_entry")" = "$SHARED/$(basename "$_us_entry")" ]; then
      do_rm "$_us_entry"
      _us_n=$((_us_n+1))
    else
      warn "保留 ${_us_entry}：不是指向真源的托管软链"
    fi
  done
  if [ "$_us_n" -gt 0 ]; then log "  移除 $_us_n 条软链：$_us_dst"; fi
  return 0
}

# ---------------------------------------------------------------- 遗留清理
# 清理某个 agent 历史私有技能目录里指向真源的软链。
# 不看检测结果：工具卸载后残留的软链不清掉，同一技能会被加载两遍。
clean_legacy_links_of() {
  _cl_id="$1"
  _cl_removed=0
  _cl_list=$(agent_legacy_list "$_cl_id")
  while [ -n "$_cl_list" ]; do
    case "$_cl_list" in
      *,*) _cl_rel="${_cl_list%%,*}"; _cl_list="${_cl_list#*,}" ;;
      *)   _cl_rel="$_cl_list"; _cl_list="" ;;
    esac
    [ -n "$_cl_rel" ] || continue
    _cl_dir="$HOME/$_cl_rel"
    [ -d "$_cl_dir" ] || continue
    # 整目录软链不能按条目清理，否则会穿透删掉真源
    if [ -L "$_cl_dir" ]; then continue; fi
    for _cl_entry in "$_cl_dir"/pua*; do
      if [ ! -e "$_cl_entry" ] && [ ! -L "$_cl_entry" ]; then continue; fi
      _cl_base=$(basename "$_cl_entry")
      if [ -L "$_cl_entry" ] && [ "$(readlink "$_cl_entry")" = "$SHARED/$_cl_base" ]; then
        do_rm "$_cl_entry"
        _cl_removed=$((_cl_removed+1))
      else
        warn "保留 ${_cl_entry}：不是指向真源的托管软链"
      fi
    done
  done
  if [ "$_cl_removed" -gt 0 ]; then
    log "  $(agent_label "$_cl_id")：清理 $_cl_removed 条历史软链"
  fi
  return 0
}

clean_legacy_links() {
  for _cll_id in $AGENT_IDS; do
    clean_legacy_links_of "$_cll_id"
  done
  return 0
}

# ---------------------------------------------------------------- 各 agent 安装
install_plugin() {
  if [ "$DRY_RUN" = "1" ]; then
    plan "安装 Claude Code plugin pua@pua-skills（来源 ${SRC}）"
    return 0
  fi
  claude plugin marketplace add "$SRC" >/dev/null 2>&1 || true
  if claude plugin install pua@pua-skills -y --json >/dev/null 2>&1; then
    ok "Claude Code：plugin pua@pua-skills 已装（$(repo_version)）"
  else
    warn "plugin 安装失败，检查 claude plugin list"
  fi
  return 0
}

install_prompts() {
  _ip_dst=$(extra_target_path prompts)
  if [ -e "$_ip_dst" ] || [ -L "$_ip_dst" ]; then
    if ! extra_is_managed prompts "$1"; then
      warn "保留 ${_ip_dst}：不是安装器建立的软链（确认要覆盖请先手动移走）"
      return 0
    fi
  fi
  do_mkdir "$(dirname "$_ip_dst")"
  do_ln_force "$_ip_dst" "$SRC/commands/pua.md"
  ok "$(agent_label "$1")：提示词软链 → $_ip_dst"
}

install_command() {
  _ic_dst=$(extra_target_path command)
  if [ -e "$_ic_dst" ] || [ -L "$_ic_dst" ]; then
    if ! extra_is_managed command "$1"; then
      warn "保留 ${_ic_dst}：不是安装器建立的软链（确认要覆盖请先手动移走）"
      return 0
    fi
  fi
  do_mkdir "$(dirname "$_ic_dst")"
  do_ln_force "$_ic_dst" "$SRC/commands/pua.md"
  ok "$(agent_label "$1")：/pua 命令软链 → $_ic_dst"
}

install_extension() {
  _ie_dst=$(extension_dir "$1")
  if [ -e "$_ie_dst" ] || [ -L "$_ie_dst" ]; then
    if ! extra_is_managed extension "$1"; then
      warn "保留 ${_ie_dst}：不是安装器建立的扩展目录（确认要覆盖请先手动移走）"
      return 0
    fi
  fi
  do_mkdir "$(dirname "$_ie_dst")"
  do_rmtree "$_ie_dst"
  do_cpr "$SRC/pi/pua" "$_ie_dst"
  ok "$(agent_label "$1")：扩展 → $_ie_dst"
}

install_extras() {
  _ix_id="$1"
  _ix_list=$(agent_extra_list "$_ix_id")
  while [ -n "$_ix_list" ]; do
    case "$_ix_list" in
      *,*) _ix_kind="${_ix_list%%,*}"; _ix_list="${_ix_list#*,}" ;;
      *)   _ix_kind="$_ix_list"; _ix_list="" ;;
    esac
    case "$_ix_kind" in
      prompts)   install_prompts "$_ix_id" ;;
      command)   install_command "$_ix_id" ;;
      extension) install_extension "$_ix_id" ;;
      plugin)
        if claude_cli_available; then
          install_plugin
        else
          warn "未找到 claude CLI，Claude Code 跳过（不写入任何文件）"
        fi ;;
    esac
  done
  return 0
}

do_install_agent() {
  _di_id="$1"
  if agent_is_universal "$_di_id"; then
    # 直读公共目录：不写任何技能文件，只处理附加落盘物
    if [ -z "$(agent_extra_list "$_di_id")" ]; then
      log "  $(agent_label "$_di_id") 直读共享目录，无需安装文件"
    fi
    install_extras "$_di_id"
    return 0
  fi
  _di_priv=$(agent_private_dir "$_di_id")
  if [ -n "$_di_priv" ]; then
    link_skills_into "$HOME/$_di_priv"
    ok "$(agent_label "$_di_id")：已软链到 ~/${_di_priv}"
  fi
  install_extras "$_di_id"
  return 0
}

# ---------------------------------------------------------------- 各 agent 卸载
uninstall_extras() {
  _ux_id="$1"
  _ux_list=$(agent_extra_list "$_ux_id")
  while [ -n "$_ux_list" ]; do
    case "$_ux_list" in
      *,*) _ux_kind="${_ux_list%%,*}"; _ux_list="${_ux_list#*,}" ;;
      *)   _ux_kind="$_ux_list"; _ux_list="" ;;
    esac
    case "$_ux_kind" in
      prompts|command)
        _ux_dst=$(extra_target_path "$_ux_kind")
        if extra_is_managed "$_ux_kind" "$_ux_id"; then
          do_rm "$_ux_dst"
        elif [ -e "$_ux_dst" ] || [ -L "$_ux_dst" ]; then
          warn "保留 ${_ux_dst}：不是安装器建立的软链"
        fi ;;
      extension)
        _ux_dst=$(extension_dir "$_ux_id")
        if extra_is_managed extension "$_ux_id"; then
          do_rmtree "$_ux_dst"
        elif [ -e "$_ux_dst" ] || [ -L "$_ux_dst" ]; then
          warn "保留 ${_ux_dst}：不是安装器建立的扩展目录"
        fi ;;
      plugin)
        if claude_cli_available; then
          if [ "$DRY_RUN" = "1" ]; then
            plan "卸载 Claude Code plugin pua@pua-skills"
          elif claude plugin list 2>/dev/null | grep -q "pua@pua-skills"; then
            claude plugin uninstall pua@pua-skills -y >/dev/null 2>&1 || \
              claude plugin uninstall pua@pua-skills >/dev/null 2>&1 || true
          fi
        else
          warn "未找到 claude CLI，plugin 需手动卸载：claude plugin uninstall pua@pua-skills"
        fi ;;
    esac
  done
  return 0
}

do_uninstall_agent() {
  _du_id="$1"
  _du_priv=$(agent_private_dir "$_du_id")
  if [ -n "$_du_priv" ]; then
    unlink_skills_from "$HOME/$_du_priv"
  fi
  uninstall_extras "$_du_id"
  clean_legacy_links_of "$_du_id"
  ok "$(agent_label "$_du_id")：已移除安装器建立的产物"
}

# ---------------------------------------------------------------- 状态
write_state() {
  if [ "$DRY_RUN" = "1" ]; then plan "写入状态文件 $STATE_FILE"; return 0; fi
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
    if agent_detected "$id"; then _out="$_out $id"; fi
  done
  echo "${_out# }"
}

installed_agents() {
  _out=""
  for id in $AGENT_IDS; do
    if agent_installed "$id"; then _out="$_out $id"; fi
  done
  echo "${_out# }"
}

wired_agents() {
  _out=""
  for id in $AGENT_IDS; do
    if agent_wired "$id"; then _out="$_out $id"; fi
  done
  echo "${_out# }"
}

# 已就位且需要写文件的 agent：升级默认只刷新这些。
# 不写文件的直读 agent 没有专属资产，共享目录已在全局同步里刷新过了。
wired_writing_agents() {
  _out=""
  for id in $AGENT_IDS; do
    if agent_writes_files "$id" && agent_wired "$id"; then _out="$_out $id"; fi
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
    if ! agent_detected "$id" && agent_own_assets "$id"; then
      warn "    本机未检测到该工具，但存在该 agent 专属的 pua 资产残留（未自动删除，确认后可单独卸载）"
    fi
    broken_extra_links "$id" | while IFS= read -r _bl; do
      [ -n "$_bl" ] || continue
      warn "    附加落盘物已断链：${_bl}（目标不存在，重新安装可修复）"
    done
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
    printf -v "_st${_i}" '%s' "$_s"
    # 不写任何文件的 agent 列出但不可勾选
    if agent_writes_files "$_id"; then
      printf -v "_sel${_i}" '%s' 1
    else
      printf -v "_sel${_i}" '%s' 0
    fi
  done
  TUI_N=$_i
  CHECKED=""
  for _id in $TUI_PRESELECT; do
    if ! agent_writes_files "$_id"; then continue; fi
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
    _st_ref="_st${_i}"
    _s="${!_st_ref}"
    _sel_ref="_sel${_i}"
    _sel="${!_sel_ref}"
    if [ "$_sel" = "0" ]; then
      _box=$'\033[90m·\033[0m'
      _name=$'\033[90m'"$(agent_label "$_id") · $_s"$'\033[0m'
    else
      case " $CHECKED " in
        *" $_id "*) _box=$'\033[32m◉\033[0m' ;;
        *)          _box=$'\033[90m○\033[0m' ;;
      esac
      _name="$(agent_label "$_id") · $_s"
    fi
    printf '\r\033[2K %s%s %s\n' "$_ptr" "$_box" "$_name"
  done
  TUI_LINES=$_i
}

tui_toggle() {
  _i=0; _id=""
  for _x in $AGENT_IDS; do
    _i=$((_i+1))
    [ "$_i" = "$TUI_CUR" ] && _id="$_x"
  done
  _tsel_ref="_sel${TUI_CUR}"
  _sel="${!_tsel_ref}"
  if [ "$_sel" = "0" ]; then return 0; fi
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
        _selall=""
        for _z in $AGENT_IDS; do
          if agent_writes_files "$_z"; then _selall="$_selall $_z"; fi
        done
        _selall="${_selall# }"
        _c=0; for _z in $CHECKED; do _c=$((_c+1)); done
        _total=0; for _z in $_selall; do _total=$((_total+1)); done
        if [ "$_c" -ge "$_total" ]; then CHECKED=""; else CHECKED="$_selall"; fi ;;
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
      agent_known "$id" || die "未知 agent：${id}（可用：${AGENT_IDS}）"
    done
    return 0
  fi

  # 默认值：安装=已检测到且未装；升级/卸载=资产已就位。
  # 不写任何文件的 agent 不进可选列表。
  _default=""
  for id in $AGENT_IDS; do
    if ! agent_writes_files "$id"; then continue; fi
    case "$_act" in
      install)   if agent_detected "$id" && ! agent_installed "$id"; then _default="$_default $id"; fi ;;
      upgrade|uninstall) if agent_wired "$id"; then _default="$_default $id"; fi ;;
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

  # 非 TTY 回退：数字序号输入（序号与上方 show_status 列表一致）
  show_status
  log "请选择 agent（序号，逗号分隔；a=全部；回车=默认 ${_default}）"
  read_line _sel "" "$_default"
  case "$_sel" in
    a|A|all)
      SELECTED=""
      for id in $AGENT_IDS; do
        if agent_writes_files "$id"; then SELECTED="$SELECTED $id"; fi
      done
      SELECTED="${SELECTED# }"
      [ -n "$SELECTED" ] || die "没有可处理的 agent"
      return 0 ;;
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
    # 与 TUI 保持一致：不写文件的 agent 不可选
    if ! agent_writes_files "$_pick"; then
      die "$(agent_label "$_pick") 直读共享目录、无需安装文件，不可选"
    fi
    case " $SELECTED " in *" $_pick "*) ;; *) SELECTED="$SELECTED $_pick" ;; esac
  done
  SELECTED="${SELECTED# }"
  [ -n "$SELECTED" ] || die "没有选择任何 agent"
}

# 选中的 agent 里未检测到的给出告警，但仍然处理（给装在非常规路径的用户留逃生舱）。
# claude-code 缺 CLI 的情况由安装阶段单独处理，这里不重复告警。
warn_undetected() {
  for _wu_id in $SELECTED; do
    [ "$_wu_id" = "claude-code" ] && continue
    if ! agent_detected "$_wu_id"; then
      warn "$(agent_label "$_wu_id") 本机未检测到（PATH 中无对应可执行文件，也未安装应用），仍按显式点名继续处理"
    fi
  done
}

# ---------------------------------------------------------------- 三个动作
action_install() {
  step "安装 pua 技能"
  # 先让用户确认，再动文件系统：状态判定不依赖源码目录，可以安全前置。
  # 否则在 TUI 里按 q 取消时，真源已同步、遗留软链已删，却提示「没有做任何修改」。
  select_agents install
  warn_undetected
  ensure_source
  copy_shared_skills
  step "清理历史遗留软链"
  clean_legacy_links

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
  step "清理历史遗留软链"
  clean_legacy_links
  if [ -z "$AGENTS_SPEC" ]; then
    AGENTS_SPEC="$(wired_writing_agents)"
    [ -z "$AGENTS_SPEC" ] && AGENTS_SPEC="$(detected_agents)"
  fi
  select_agents upgrade
  warn_undetected

  for id in $SELECTED; do
    # 升级不得为未检测到且无资产的 agent 新建文件
    if ! agent_detected "$id" && ! agent_wired "$id"; then
      warn "$(agent_label "$id") 未检测到且无 pua 资产，升级跳过（不新建任何文件）"
      continue
    fi
    case "$id" in
      claude-code)
        if claude_cli_available; then
          if [ "$DRY_RUN" = "1" ]; then
            plan "更新 Claude Code plugin pua@pua-skills"
          else
            claude plugin marketplace update pua-skills >/dev/null 2>&1 || true
            claude plugin update pua@pua-skills >/dev/null 2>&1 || \
              claude plugin install pua@pua-skills -y --json >/dev/null 2>&1 || true
            ok "Claude Code：plugin 已更新到 $(repo_version)"
          fi
        else
          warn "未找到 claude CLI，Claude Code 跳过（不写入任何文件）"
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
    _inst="$(wired_agents)"
    [ -z "$_inst" ] && { warn "没有检测到已接入的 agent"; return 0; }
  fi
  select_agents uninstall

  # 卸载前先算清楚：卸完之后还有没有 agent 专属的 pua 资产。
  # 还有的话就不能删共享目录与源码，否则它们会显示「已接入」但实际已断链。
  # 只看专属资产：直读且无附加物的 agent 没有专属资产，不应该挡住彻底清理。
  _remaining=""
  for id in $AGENT_IDS; do
    agent_own_assets "$id" || continue
    case " $SELECTED " in *" $id "*) ;; *) _remaining="$_remaining $id" ;; esac
  done
  _remaining="${_remaining# }"
  _full=0
  if [ -z "$_remaining" ]; then _full=1; fi

  for id in $SELECTED; do
    do_uninstall_agent "$id"
  done

  if [ "$PURGE" = "1" ] && [ "$_full" != "1" ]; then
    warn "--purge 只在全量卸载时生效；仍有 agent 保留专属 pua 资产（${_remaining}），已忽略"
    PURGE=0
  fi
  if [ "$_full" = "1" ] && [ "$PURGE" != "1" ] && [ "$ASSUME_YES" != "1" ] && [ "$DRY_RUN" != "1" ]; then
    if ask_yes_no "是否同时删除共享目录 $SHARED/pua* ？" n; then PURGE=1; fi
  fi
  if [ "$PURGE" = "1" ]; then
    _pg_names=$(skill_names)
    if [ -z "$_pg_names" ]; then
      warn "无法枚举技能清单（本地源码缺失），共享目录未删除，请手动确认：$SHARED"
    else
      for _pg_name in $_pg_names; do
        do_rmtree "$SHARED/$_pg_name"
      done
      ok "共享技能已删除"
    fi
    if [ "$DRY_RUN" = "1" ]; then
      plan "删除本地源码 ${SRC}"
    elif [ "$PURGE_EXPLICIT" = "1" ]; then
      do_rmtree "$SRC"; ok "源码已删除"
    elif ask_yes_no "是否同时删除本地源码 $SRC ？" n; then
      do_rmtree "$SRC"; ok "源码已删除"
    fi
  fi

  if [ "$_full" = "1" ]; then
    do_rm "$STATE_FILE"
  else
    write_state "$(installed_agents)"
  fi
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
    --purge)      PURGE=1; PURGE_EXPLICIT=1 ;;
    --dry-run)    DRY_RUN=1 ;;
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