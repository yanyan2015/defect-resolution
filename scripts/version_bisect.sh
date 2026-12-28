#!/usr/bin/env bash
# version_bisect.sh —— 在版本维度上定位缺陷首次被修复的发布版本。
#
# 用法：
#   version_bisect.sh <repo> <坏版本ref> [<好版本ref>|-] [选项]
#
# 好版本省略或写成 `-`：按仓库最新代码处理，并输出 LATEST_STATUS / LATEST_COMMIT。
# 最新代码仍存在缺陷时调用 report.sh 生成 issue 草稿或修改建议草稿。
#
# 选项：
#   --path PATH        出错文件（可多次）
#   --range S,E        全局出错行范围（基于坏版本，用于自动比较）
#   --range-path PATH=S,E  为指定路径单独设置自动比较行范围（可多次）
#   --sym SYM          全局符号判据：任一候选路径不再含它视为满足（可多次）
#   --contains TEXT    全局文本判据：任一候选路径不再含它视为满足（可多次）
#   --missing TEXT     全局补丁判据：任一候选路径含它视为满足；全部候选路径
#                      都不含它视为 BAD（可多次，ALL criteria 之间 AND）
#   --sym-path PATH=SYM        仅在该路径检查的符号判据（可多次）
#   --contains-path PATH=TEXT  仅在该路径检查的文本判据（可多次）
#   --missing-path PATH=TEXT   仅在该路径检查的“修复后出现”内容（可多次）
#   --run-cmd CMD      判据命令（三态约定见下，不能与静态判据混用）
#   --timeout SEC      判据截止时间（默认 300；超时 -> UNKNOWN 并终止进程组）
#   --error-file FILE  报错原文（用于生成未修复报告）
#   --all-versions     列出并判定所有发布线的全部版本
#   --tag-list         只列出版本序列
#
# 判据退出码三态（与 verify.sh 一致）：
#   0 = VERIFIED_BAD   缺陷仍存在
#   1 = VERIFIED_GOOD  缺陷已消失
#   125 或其它非 0     UNKNOWN（无法判断，不能当成 GOOD）
#
# 逐版本状态：VERIFIED_BAD / VERIFIED_GOOD / UNKNOWN。
# 只有首个 VERIFIED_GOOD 之前全部为 VERIFIED_BAD、且之后没有 VERIFIED_BAD 时，
# 才输出非空的 FIX_VERSION（ATTRIBUTION_STATUS=VERIFIED）。
#
# 自动判据（只给 --path、未给显式判据）：仅报告代码片段 UNCHANGED / CHANGED，
# 不能证明缺陷仍存在或已修复；此时逐版本状态为 UNKNOWN，输出
# AUTO_CRITERION=HEURISTIC_ONLY、AUTO_TABLE=...，且不输出 FIX_VERSION。
#
# 机器可读输出：
#   RELEASE_LINE_COUNT / TAG_SEQUENCE 或 LINE_<i>_TAG_SEQUENCE
#   VERSION_TABLE=<tag>=<status>,...
#   ATTRIBUTION_STATUS=VERIFIED|UNKNOWN_GAP|NO_VERIFIED_BAD|NO_VERIFIED_GOOD|REGRESSION|MULTIPLE_RELEASE_LINES|HEURISTIC_ONLY
#   FIX_VERSION / FIX_VERSION_RANGE / EARLIEST_VERIFIED_GOOD / LAST_VERIFIED_BAD /
#   UNKNOWN_GAP / REGRESSION / REGRESSION_VERSIONS / STILL_BROKEN_BEFORE / CHECKED
#   AUTO_CRITERION / AUTO_TABLE / AUTO_EARLIEST_CHANGED（自动判据模式）
#   多发布线时逐线输出 LINE_<i>_* 字段，顶层 FIX_VERSION 为空。
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$HERE/lib.sh"

REPO=""; BAD_REF=""; GOOD_REF=""
PATHS=(); SYMS=(); CONTAINS=(); MISSING=(); RUNCMD=""
CONTAINS_PATH=(); SYMS_PATH=(); MISSING_PATH=(); RANGE_PATH=()
RANGE=""
TAGLIST_ONLY=0; ALL_VERSIONS=0
# 判据命令的截止时间（秒）。默认取 lib.sh 的默认值，可用 --timeout 覆盖。
CRIT_TIMEOUT=""

while [ $# -gt 0 ]; do
  case "$1" in
    --path)       PATHS+=("${2:-}"); shift 2 ;;
    --path=*)     PATHS+=("${1#*=}"); shift ;;
    --range)      RANGE="${2:-}"; shift 2 ;;
    --range=*)    RANGE="${1#*=}"; shift ;;
    --range-path)      RANGE_PATH+=("${2:-}"); shift 2 ;;
    --range-path=*)    RANGE_PATH+=("${1#*=}"); shift ;;
    --sym)        SYMS+=("${2:-}"); shift 2 ;;
    --sym=*)      SYMS+=("${1#*=}"); shift ;;
    --sym-path)        SYMS_PATH+=("${2:-}"); shift 2 ;;
    --sym-path=*)      SYMS_PATH+=("${1#*=}"); shift ;;
    --contains)   CONTAINS+=("${2:-}"); shift 2 ;;
    --contains=*) CONTAINS+=("${1#*=}"); shift ;;
    --contains-path)   CONTAINS_PATH+=("${2:-}"); shift 2 ;;
    --contains-path=*) CONTAINS_PATH+=("${1#*=}"); shift ;;
    --missing)    MISSING+=("${2:-}"); shift 2 ;;
    --missing=*)  MISSING+=("${1#*=}"); shift ;;
    --missing-path)    MISSING_PATH+=("${2:-}"); shift 2 ;;
    --missing-path=*)  MISSING_PATH+=("${1#*=}"); shift ;;
    --run-cmd)    RUNCMD="${2:-}"; shift 2 ;;
    --run-cmd=*)  RUNCMD="${1#*=}"; shift ;;
    --timeout)    CRIT_TIMEOUT="${2:-}"; shift 2 ;;
    --timeout=*)  CRIT_TIMEOUT="${1#*=}"; shift ;;
    --error-file) DR_ERROR_FILE="${2:-}"; shift 2 ;;
    --error-file=*) DR_ERROR_FILE="${1#*=}"; shift ;;
    --tag-list)   TAGLIST_ONLY=1; shift ;;
    --all-versions) ALL_VERSIONS=1; shift ;;
    -h|--help)    awk 'NR > 1 && /^set -euo/ { exit } NR > 1 { print }' "$0"; exit 0 ;;
    # 单独的 "-" 是**位置参数**（好版本未知），不是选项 —— 必须在 -*) 之前处理。
    # 否则 `version_bisect.sh repo v1.0.0 -` 会被当成未知参数而报错。
    -)            if [ -z "$REPO" ]; then REPO="$1"; elif [ -z "$BAD_REF" ]; then BAD_REF="$1"
                  elif [ -z "$GOOD_REF" ]; then GOOD_REF="$1"; else die "多余参数: $1"; fi; shift ;;
    -*)           die "未知参数: $1" ;;
    *)            if [ -z "$REPO" ]; then REPO="$1"; elif [ -z "$BAD_REF" ]; then BAD_REF="$1"
                  elif [ -z "$GOOD_REF" ]; then GOOD_REF="$1"; else die "多余参数: $1"; fi; shift ;;
  esac
done
[ -n "$REPO" ] && [ -n "$BAD_REF" ] \
  || die "用法: version_bisect.sh <repo> <bad-ref> [<good-ref>|-] [选项]
    好版本可省略或写成 -（表示「不清楚问题是否已修复」）—— 此时按仓库最新代码处理。"
require_git_repo "$REPO"
REPO=$(cd "$REPO" && pwd)
BAD_SHA=$(resolve_ref "$REPO" "$BAD_REF") || die "坏版本无法解析: $BAD_REF"

# 好版本未知：用户不确定问题是否已经修复。此时取**仓库最新代码**作为检查终点。
# 这是主场景里很常见的一种输入：用户只知道"v1.0.0 上有这个错"，不知道后来有没有修。
# 若最终判定最新版仍有该缺陷，输出会明确指出「最新代码上问题仍然存在」，
# 并给出下一步建议（见文件末尾），而不是硬凑一个 FIX_VERSION。
GOOD_UNKNOWN=0
if [ -z "$GOOD_REF" ] || [ "$GOOD_REF" = "-" ]; then
  GOOD_UNKNOWN=1
  GOOD_SHA=$(git -C "$REPO" rev-parse --verify --quiet HEAD 2>/dev/null || true)
  [ -n "$GOOD_SHA" ] || die "仓库没有任何提交，无法确定最新代码"
  GOOD_REF="HEAD（最新代码，未指定修复版本）"
else
  GOOD_SHA=$(resolve_ref "$REPO" "$GOOD_REF") || die "好版本无法解析: $GOOD_REF"
fi
# 路径规范化 + 去重；绑定式判据（--*-path PATH=VALUE）中的路径自动加入 PATHS。
# 兼容 Bash 3.2：不使用关联数组，逐项线性查找。
_norm_paths=()
_add_norm_path() {
  local np="$1" ep found=0
  [ -n "$np" ] || die "路径不能为空"
  for ep in ${_norm_paths[@]+"${_norm_paths[@]}"}; do
    [ "$ep" = "$np" ] && { found=1; break; }
  done
  [ "$found" = "1" ] || _norm_paths+=("$np")
}
for i in "${!PATHS[@]}"; do
  [ -n "${PATHS[$i]}" ] || die "--path 不能为空"
  PATHS[$i]=$(rel_path "$REPO" "${PATHS[$i]}")
  _add_norm_path "${PATHS[$i]}"
done

_norm_range() {
  local r="$1" what="$2" s e
  case "$r" in *,*) ;; *) die "${what} 需要 S,E 形式: $r" ;; esac
  s="${r%%,*}"; e="${r##*,}"
  case "$s" in ''|*[!0-9]*) die "${what} 起始行必须为正整数: $r" ;; esac
  case "$e" in ''|*[!0-9]*) die "${what} 结束行必须为正整数: $r" ;; esac
  [ "$s" -ge 1 ] && [ "$e" -ge 1 ] || die "${what} 行号必须 >= 1: $r"
  [ "$s" -le "$e" ] || die "${what} 起始行不能大于结束行: $r"
}

# 调用后在 NORM_SPEC_OUT 中返回规范化结果；在父 shell 中执行以保留 _norm_paths 更新。
NORM_SPEC_OUT=""
_norm_path_spec() {
  local spec="$1" what="$2" bp bv
  case "$spec" in *=*) ;; *) die "${what} 需要 PATH=VALUE 形式: $spec" ;; esac
  bp="${spec%%=*}"; bv="${spec#*=}"
  [ -n "$bp" ] || die "${what} 缺少路径: $spec"
  [ -n "$bv" ] || die "${what} 缺少判据文本: $spec"
  bp=$(rel_path "$REPO" "$bp")
  _add_norm_path "$bp"
  NORM_SPEC_OUT="${bp}=${bv}"
}

_norm_range_path_spec() {
  local spec="$1" bp br
  case "$spec" in *=*) ;; *) die "--range-path 需要 PATH=S,E 形式: $spec" ;; esac
  bp="${spec%%=*}"; br="${spec#*=}"
  [ -n "$bp" ] || die "--range-path 缺少路径: $spec"
  _norm_range "$br" "--range-path"
  bp=$(rel_path "$REPO" "$bp")
  _add_norm_path "$bp"
  NORM_SPEC_OUT="${bp}=${br}"
}

[ -z "${RANGE:-}" ] || _norm_range "$RANGE" "--range"

_norm_range_paths=()
for _spec in ${RANGE_PATH[@]+"${RANGE_PATH[@]}"}; do
  _norm_range_path_spec "$_spec"
  _norm_range_paths+=("$NORM_SPEC_OUT")
done
RANGE_PATH=(${_norm_range_paths[@]+"${_norm_range_paths[@]}"})

_norm_contains_paths=()
for _spec in ${CONTAINS_PATH[@]+"${CONTAINS_PATH[@]}"}; do
  _norm_path_spec "$_spec" "--contains-path"
  _norm_contains_paths+=("$NORM_SPEC_OUT")
done
CONTAINS_PATH=(${_norm_contains_paths[@]+"${_norm_contains_paths[@]}"})

_norm_syms_paths=()
for _spec in ${SYMS_PATH[@]+"${SYMS_PATH[@]}"}; do
  _norm_path_spec "$_spec" "--sym-path"
  _norm_syms_paths+=("$NORM_SPEC_OUT")
done
SYMS_PATH=(${_norm_syms_paths[@]+"${_norm_syms_paths[@]}"})

_norm_missing_paths=()
for _spec in ${MISSING_PATH[@]+"${MISSING_PATH[@]}"}; do
  _norm_path_spec "$_spec" "--missing-path"
  _norm_missing_paths+=("$NORM_SPEC_OUT")
done
MISSING_PATH=(${_norm_missing_paths[@]+"${_norm_missing_paths[@]}"})

PATHS=(${_norm_paths[@]+"${_norm_paths[@]}"})

# 判据命令的截止时间。校验集中在 criterion_timeout 里：
# 显式参数、环境变量 DR_CRITERION_TIMEOUT 哪个非法都**报错**而不是悄悄用默认值 ——
# 用户以为设了 10 秒结果跑满 300 秒，比报错更难察觉。
CRIT_TIMEOUT=$(criterion_timeout "$CRIT_TIMEOUT") \
  || die "--timeout / 环境变量 DR_CRITERION_TIMEOUT 非法（详见上方错误信息）"

# --run-cmd 与静态判据不能混用：两者的"GOOD"定义不同（一个是命令退出码，
# 一个是内容比对），混在一起时"修复版本"的含义取决于实现细节，
# 属于"看起来确定、实际上不确定"的危险组合 —— 直接报错让用户选一个。
HAS_STATIC=0
{ [ "${#CONTAINS[@]}" -gt 0 ] || [ "${#SYMS[@]}" -gt 0 ] || [ "${#MISSING[@]}" -gt 0 ] \
  || [ "${#CONTAINS_PATH[@]}" -gt 0 ] || [ "${#SYMS_PATH[@]}" -gt 0 ] \
  || [ "${#MISSING_PATH[@]}" -gt 0 ]; } && HAS_STATIC=1
if [ -n "$RUNCMD" ] && [ "$HAS_STATIC" = "1" ]; then
  die "--run-cmd 不能与 --contains/--sym/--missing 混用。
    两者对「已修复」的判定方式不同（命令退出码 vs 内容比对），混用会让
    FIX_VERSION 的含义不明确。请只保留其中一种判据。"
fi

# --- 版本序列（统一算法：发布线 + first-parent 拓扑）--------------------------
TMPROOT=$(mktmpdir)
CACHE_DIR="$TMPROOT/cache"
SEQ_TMP="$TMPROOT/seq"
mkdir -p "$CACHE_DIR" "$SEQ_TMP"
DR_ACTIVE_WT=""
cleanup_version_tmp() {
  dr_kill_active
  if [ -n "${DR_ACTIVE_WT:-}" ]; then
    git -C "$REPO" worktree remove --force "$DR_ACTIVE_WT" >/dev/null 2>&1 || true
    DR_ACTIVE_WT=""
  fi
  rm -rf "$TMPROOT" 2>/dev/null || true
}
trap cleanup_version_tmp EXIT
trap 'cleanup_version_tmp; exit 130' INT TERM

select_release_lines "$REPO" "$BAD_SHA" "$GOOD_SHA" "$ALL_VERSIONS" "$SEQ_TMP"

printf '=== 版本序列（%s → %s）===\n' "$BAD_REF" "$GOOD_REF"
if [ "$GOOD_UNKNOWN" = "1" ]; then
  printf '（未指定修复版本 —— 按仓库最新代码处理；若最新版仍有该缺陷，会生成下一步建议）\n'
fi
if [ "${DR_LINE_COUNT:-0}" = "0" ]; then
  printf '（区间内没有任何发布标签）\n'
  printf 'TAG_SEQUENCE=\n'
  if [ "$TAGLIST_ONLY" = "1" ]; then exit 0; fi
  warn "该仓库在此区间无 tag，无法做版本维度判定。"
  warn "可能原因：项目用 release 分支发版、tag 命名不同、或区间内确实没有发版。"
  warn "替代方案：用分支/commit 作为版本锚点，或用 --all-versions 列出全部标签再确认范围。"
  exit 0
fi
printf 'RELEASE_LINE_COUNT=%s\n' "$DR_LINE_COUNT"
_li=1
while [ "$_li" -le "$DR_LINE_COUNT" ]; do
  if [ "$DR_LINE_COUNT" = "1" ]; then
    printf '发布线: '
  else
    _tip=$(cut -f1 "$SEQ_TMP/line_$_li.tip" 2>/dev/null | head -1)
    printf '发布线 %s（tip %s）: ' "$_li" "${_tip:-?}"
  fi
  _seq=$(cut -f1 "$SEQ_TMP/line_$_li.tsv" | awk '{ printf "%s%s", sep, $0; sep=" " } END { print "" }')
  printf '%s\n' "$_seq"
  if [ "$DR_LINE_COUNT" = "1" ]; then
    printf 'TAG_SEQUENCE=%s\n' "$_seq"
  else
    printf 'LINE_%s_TAG_SEQUENCE=%s\n' "$_li" "$_seq"
  fi
  while IFS=$'\t' read -r _t _tc _td; do
    [ -n "$_t" ] || continue
    printf '  %-20s %s\n' "$_t" "$(git -C "$REPO" log -1 --format='%ad  %s' --date=short "$_tc" 2>/dev/null)"
  done < "$SEQ_TMP/line_$_li.tsv"
  _li=$((_li+1))
done

if [ "$TAGLIST_ONLY" = "1" ]; then exit 0; fi

# --- 构造判据 -----------------------------------------------------------------
# 判据元数据按“一判据一目录”保存，兼容 Bash 3.2 且不依赖分隔符转义。
CRIT_DIR="$TMPROOT/criteria"
mkdir -p "$CRIT_DIR"
CRIT_ACTIVE=0
CONTAINS_VALID=""
MISSING_VALID=""
SYMS_VALID=""

# 自动判据模式（仅用于变化检测，不是缺陷验证结论）
AUTO_MODE=0
AUTO_DIR="$TMPROOT/auto"
mkdir -p "$AUTO_DIR"
AUTO_TOTAL=0
AUTO_HAS_BASE=0
AUTO_DETAIL=""
CHECK_AUTO_STATUS=""

_add_criterion() {  # $1=kind $2=scope(global|path) $3=path $4=value
  local kind="$1" scope="$2" cpath="$3" val="$4" d
  CRIT_ACTIVE=$((CRIT_ACTIVE + 1))
  d="$CRIT_DIR/$CRIT_ACTIVE"
  mkdir -p "$d"
  printf '%s' "$kind" > "$d/kind"
  printf '%s' "$scope" > "$d/scope"
  printf '%s' "$cpath" > "$d/path"
  printf '%s' "$val" > "$d/value"
  case "$kind" in
    contains) CONTAINS_VALID="${CONTAINS_VALID}${val}"$'\n' ;;
    sym)      SYMS_VALID="${SYMS_VALID}${val}"$'\n' ;;
    missing)  MISSING_VALID="${MISSING_VALID}${val}"$'\n' ;;
  esac
}

_bad_path_exists() { git -C "$REPO" cat-file -e "$BAD_SHA:$1" 2>/dev/null; }
_bad_path_contains() {  # $1=path $2=text
  local t
  t=$(git -C "$REPO" show "$BAD_SHA:$1" 2>/dev/null || true)
  printf '%s' "$t" | grep -qF -- "$2"
}

# 1) 全局 --contains / --sym：任一候选路径在坏版本中存在即有效
for _c in ${CONTAINS[@]+"${CONTAINS[@]}"}; do
  _found=0
  for _p in ${PATHS[@]+"${PATHS[@]}"}; do
    _bad_path_exists "$_p" || continue
    if _bad_path_contains "$_p" "$_c"; then _found=1; break; fi
  done
  if [ "$_found" = "1" ]; then
    _add_criterion contains global "*" "$_c"
  else
    warn "--contains '$_c' 在坏版本中就不存在，不能用于判定「该内容已消失」，已忽略"
    warn "              请改用坏版本里**确实存在**的报错现场文本（如报错那一行代码）"
  fi
done
for _s in ${SYMS[@]+"${SYMS[@]}"}; do
  _found=0
  for _p in ${PATHS[@]+"${PATHS[@]}"}; do
    _bad_path_exists "$_p" || continue
    if _bad_path_contains "$_p" "$_s"; then _found=1; break; fi
  done
  if [ "$_found" = "1" ]; then
    _add_criterion sym global "*" "$_s"
  else
    warn "--sym '$_s' 在坏版本中就不存在，不能用于判定「该符号已消失」，已忽略"
  fi
done

# 2) 全局 --missing：必须在坏版本的**所有候选路径**中都不存在才有效。
#    后续判定的满足条件是“任一候选路径含它”——不能要求每个路径都出现。
for _m in ${MISSING[@]+"${MISSING[@]}"}; do
  _ok=1; _readable=0
  for _p in ${PATHS[@]+"${PATHS[@]}"}; do
    _bad_path_exists "$_p" || continue
    _readable=1
    if _bad_path_contains "$_p" "$_m"; then _ok=0; break; fi
  done
  if [ "$_ok" = "1" ] && [ "$_readable" = "1" ]; then
    _add_criterion missing global "*" "$_m"
  else
    warn "--missing '$_m' 在坏版本中就存在，不能用于判定「补上了缺失的东西」，已忽略"
  fi
done

# 3) 路径绑定的 --contains-path / --sym-path / --missing-path
for _spec in ${CONTAINS_PATH[@]+"${CONTAINS_PATH[@]}"}; do
  _p="${_spec%%=*}"; _v="${_spec#*=}"
  if _bad_path_exists "$_p" && _bad_path_contains "$_p" "$_v"; then
    _add_criterion contains path "$_p" "$_v"
  else
    warn "--contains-path '$_p=$_v' 在坏版本的该路径中不存在或路径无法读取，已忽略"
  fi
done
for _spec in ${SYMS_PATH[@]+"${SYMS_PATH[@]}"}; do
  _p="${_spec%%=*}"; _v="${_spec#*=}"
  if _bad_path_exists "$_p" && _bad_path_contains "$_p" "$_v"; then
    _add_criterion sym path "$_p" "$_v"
  else
    warn "--sym-path '$_p=$_v' 在坏版本的该路径中不存在或路径无法读取，已忽略"
  fi
done
for _spec in ${MISSING_PATH[@]+"${MISSING_PATH[@]}"}; do
  _p="${_spec%%=*}"; _v="${_spec#*=}"
  if _bad_path_exists "$_p" && ! _bad_path_contains "$_p" "$_v"; then
    _add_criterion missing path "$_p" "$_v"
  else
    warn "--missing-path '$_p=$_v' 的判据在坏版本的该路径中已存在或路径无法读取，已忽略"
  fi
done

EXPLICIT_TOTAL=$(( ${#CONTAINS[@]} + ${#SYMS[@]} + ${#MISSING[@]} \
                 + ${#CONTAINS_PATH[@]} + ${#SYMS_PATH[@]} + ${#MISSING_PATH[@]} ))

if [ -z "$RUNCMD" ] && [ "$EXPLICIT_TOTAL" -gt 0 ] && [ "$CRIT_ACTIVE" -eq 0 ]; then
  die "提供的判据全部无效（在坏版本中已存在/不存在，或绑定路径不可读）。
    正确用法：
      --contains / --sym  → 给坏版本里**确实存在**的报错现场文本或符号
      --missing           → 给坏版本里**不存在**、修复后才有的内容
      --*-path PATH=VALUE → 把判据绑定到指定路径（多路径时推荐）
    可先用 git -C <repo> show <坏版本>:<文件> 确认判据文本确实存在于坏版本。"
fi

if [ "$EXPLICIT_TOTAL" -gt 0 ] && [ "$CRIT_ACTIVE" -gt 0 ] && [ -n "$RUNCMD" ]; then
  die "--run-cmd 不能与 --contains/--sym/--missing 混用"
fi

# 4) 自动判据：无显式判据且无 --run-cmd 时，为**每个路径**独立提取基线。
#    比较结果只有 UNCHANGED / CHANGED / UNKNOWN，不是缺陷的 VERIFIED_BAD/GOOD。
if [ -z "$RUNCMD" ] && [ "$EXPLICIT_TOTAL" -eq 0 ] && [ "$CRIT_ACTIVE" -eq 0 ]; then
  [ "${#PATHS[@]}" -gt 0 ] || die "没有任何判据可用。请给 --contains / --missing / --sym / --run-cmd 之一，或给 --path（自动判据需要它）。"
  AUTO_TOTAL=${#PATHS[@]}
  _ai=0
  while [ "$_ai" -lt "$AUTO_TOTAL" ]; do
    _p="${PATHS[$_ai]}"
    printf '%s' "$_p" > "$AUTO_DIR/$_ai.path"
    _ar="$RANGE"
    for _rs in ${RANGE_PATH[@]+"${RANGE_PATH[@]}"}; do
      if [ "${_rs%%=*}" = "$_p" ]; then _ar="${_rs#*=}"; fi
    done
    printf '%s' "$_ar" > "$AUTO_DIR/$_ai.range"
    _base="$AUTO_DIR/$_ai.base"
    : > "$_base"
    if git -C "$REPO" show "$BAD_SHA:$_p" > "$AUTO_DIR/$_ai.raw" 2>/dev/null; then
      if [ -n "$_ar" ]; then
        _s="${_ar%%,*}"; _e="${_ar##*,}"
        awk -v s="$_s" -v e="$_e" 'NR>=s && NR<=e { print; n++; if (n>=5) exit }' \
          "$AUTO_DIR/$_ai.raw" > "$_base"
      else
        head -20 "$AUTO_DIR/$_ai.raw" > "$_base"
      fi
      [ -s "$_base" ] && AUTO_HAS_BASE=$((AUTO_HAS_BASE + 1))
    fi
    _ai=$((_ai + 1))
  done
  [ "$AUTO_HAS_BASE" -gt 0 ] || die "没有任何判据可用：无法从坏版本提取自动比较基线。请提供 --contains / --missing / --sym / --run-cmd 或可读取的 --path。"
  AUTO_MODE=1
  note "未给显式判据：自动比较仅用于代码变化检测（UNCHANGED/CHANGED），不能单独确认缺陷已修复，不会输出 FIX_VERSION"
fi

# --- 三态判定 -----------------------------------------------------------------
CHECK_STATUS=""
CHECK_REASON=""
RUN_COUNT=0

# 路径在该版本里是否可读。不可读时返回 1 并设置 PATH_UNREADABLE_REASON。
PATH_UNREADABLE_REASON=""
path_readable() {
  local repo="$1" sha="$2" p="$3"
  PATH_UNREADABLE_REASON=""
  if git -C "$repo" cat-file -e "$sha:$p" 2>/dev/null; then
    return 0
  fi
  local del ren
  del=$(git -C "$repo" log --diff-filter=D --name-only --format='' -1 "$sha" -- "$p" 2>/dev/null | awk 'NR==1 { x=$0 } END { if (x != "") print x }')
  if [ -n "$del" ]; then
    PATH_UNREADABLE_REASON="文件在版本 $sha 之前已被删除"
    return 1
  fi
  ren=$(git -C "$repo" log --diff-filter=R -M --name-status --format='' -1 "$sha" 2>/dev/null | awk 'NR==1 { x=$0 } END { if (x != "") print x }')
  if [ -n "$ren" ]; then
    PATH_UNREADABLE_REASON="文件在版本 $sha 之前被重命名（${ren}）"
    return 1
  fi
  PATH_UNREADABLE_REASON="文件在版本 $sha 中不存在或无法读取"
  return 1
}

# 自动比较：每个路径用自己的基线比较，绝不拿一个文件的内容去比另一个文件。
check_auto_version() {
  local tc="$1" idx=0 p base range raw nowf st
  local any_changed=0 any_unknown=0 details=""
  while [ "$idx" -lt "$AUTO_TOTAL" ]; do
    p=$(cat "$AUTO_DIR/$idx.path")
    base="$AUTO_DIR/$idx.base"
    if [ ! -s "$base" ]; then
      any_unknown=1
      details="${details:+$details; }$p=UNKNOWN(坏版本中无法提取基线)"
      idx=$((idx + 1)); continue
    fi
    if ! path_readable "$REPO" "$tc" "$p"; then
      any_unknown=1
      details="${details:+$details; }$p=UNKNOWN($PATH_UNREADABLE_REASON)"
      idx=$((idx + 1)); continue
    fi
    range=$(cat "$AUTO_DIR/$idx.range")
    raw="$AUTO_DIR/$idx.raw_now"; nowf="$AUTO_DIR/$idx.now"
    if ! git -C "$REPO" show "$tc:$p" > "$raw" 2>/dev/null; then
      any_unknown=1
      details="${details:+$details; }$p=UNKNOWN(读取内容失败)"
      idx=$((idx + 1)); continue
    fi
    if [ -n "$range" ]; then
      local s e
      s="${range%%,*}"; e="${range##*,}"
      awk -v s="$s" -v e="$e" 'NR>=s && NR<=e { print; n++; if (n>=5) exit }' \
        "$raw" > "$nowf"
    else
      head -20 "$raw" > "$nowf"
    fi
    if cmp -s "$base" "$nowf"; then st="UNCHANGED"; else st="CHANGED"; any_changed=1; fi
    details="${details:+$details; }$p=$st"
    idx=$((idx + 1))
  done
  AUTO_DETAIL="$details"
  if [ "$any_unknown" = "1" ]; then
    CHECK_AUTO_STATUS="UNKNOWN"
  elif [ "$any_changed" = "1" ]; then
    CHECK_AUTO_STATUS="CHANGED"
  else
    CHECK_AUTO_STATUS="UNCHANGED"
  fi
}

# 在 worktree 里跑用户命令，按三态约定解释退出码。
run_criterion() {
  local repo="$1" sha="$2" cmd="$3"
  local WT TMPV rc
  TMPV=$(mktmpdir)
  WT="$TMPV/wt"
  if ! git -C "$repo" worktree add --detach "$WT" "$sha" >/dev/null 2>&1; then
    rm -rf "$TMPV" 2>/dev/null || true
    CHECK_STATUS="UNKNOWN"
    CHECK_REASON="worktree 创建失败（无法在该版本上执行判据命令）"
    return 0
  fi
  DR_ACTIVE_WT="$WT"
  RUN_COUNT=$((RUN_COUNT + 1))
  set +e
  dr_run_criterion "$WT" "$cmd" "$CRIT_TIMEOUT" >"$TMPV/run.out" 2>&1
  rc="$DR_CRIT_RAW_RC"
  set -e
  git -C "$repo" worktree remove --force "$WT" >/dev/null 2>&1 || true
  DR_ACTIVE_WT=""
  local out_head=""
  if [ -s "$TMPV/run.out" ]; then
    out_head=$(awk 'NR <= 10 { print "          " $0 }' "$TMPV/run.out" 2>/dev/null)
  fi
  rm -rf "$TMPV" 2>/dev/null || true

  if [ "$DR_CRIT_TIMED_OUT" = "yes" ]; then
    CHECK_STATUS="UNKNOWN"
    CHECK_REASON="判据命令超时（超过 ${CRIT_TIMEOUT} 秒）—— 视为无法判断; 超时不是缺陷已消失，不能当成已修复; 输出: $out_head"
    return 0
  fi

  case "$rc" in
    0)   CHECK_STATUS="BAD";     CHECK_REASON="判据命令返回 0（缺陷仍存在）" ;;
    1)   CHECK_STATUS="GOOD";    CHECK_REASON="判据命令返回 1（缺陷已消失）" ;;
    125) CHECK_STATUS="UNKNOWN"; CHECK_REASON="判据命令返回 125（显式跳过：该版本无法判断）" ;;
    *)   CHECK_STATUS="UNKNOWN"
         CHECK_REASON="判据命令返回 ${rc}（非 0/1/125）—— 视为无法判断; 约定: 0=BAD(缺陷仍在) 1=GOOD(缺陷已消失) 125=UNKNOWN(跳过); 非预期退出码通常意味着构建环境异常（缺编译器/缺依赖），不能当成已修复; 输出: $out_head" ;;
  esac
  return 0
}

# 显式静态判据：逐判据/逐路径求值。
#   * 任一判据明确不满足 → BAD
#   * 否则任一路径不可读/无法确认 → UNKNOWN
#   * 全部满足 → GOOD
# 全局 --contains/--sym：任一候选路径仍含即 BAD；全部不含且无不可读路径才满足。
# 全局 --missing：任一候选路径含即满足；全部不含且无不可读路径才 BAD。
# 绑定 --*-path：只检查指定路径。
check_static_version() {
  local tc="$1" any_bad=0 any_unknown=0 reasons=""
  local ci=1 cdir kind scope cpath cval p text found unreadable
  while [ "$ci" -le "$CRIT_ACTIVE" ]; do
    cdir="$CRIT_DIR/$ci"
    kind=$(cat "$cdir/kind")
    scope=$(cat "$cdir/scope")
    cpath=$(cat "$cdir/path")
    cval=$(cat "$cdir/value")
    if [ "$scope" = "path" ]; then
      p="$cpath"
      if ! path_readable "$REPO" "$tc" "$p"; then
        any_unknown=1
        reasons="${reasons:+$reasons; }$p 无法检查: $PATH_UNREADABLE_REASON"
      else
        text=$(git -C "$REPO" show "$tc:$p" 2>/dev/null || true)
        case "$kind" in
          contains|sym)
            if printf '%s' "$text" | grep -qF -- "$cval"; then
              any_bad=1
              reasons="${reasons:+$reasons; }$p 仍含 '$cval'"
            fi ;;
          missing)
            if ! printf '%s' "$text" | grep -qF -- "$cval"; then
              any_bad=1
              reasons="${reasons:+$reasons; }$p 尚缺 '$cval'"
            fi ;;
        esac
      fi
    else
      case "$kind" in
        contains|sym)
          found=0; unreadable=0
          for p in ${PATHS[@]+"${PATHS[@]}"}; do
            if ! path_readable "$REPO" "$tc" "$p"; then unreadable=1; continue; fi
            text=$(git -C "$REPO" show "$tc:$p" 2>/dev/null || true)
            if printf '%s' "$text" | grep -qF -- "$cval"; then
              found=1
              reasons="${reasons:+$reasons; }$p 仍含 '$cval'"
              break
            fi
          done
          if [ "$found" = "1" ]; then
            any_bad=1
          elif [ "$unreadable" = "1" ]; then
            any_unknown=1
            reasons="${reasons:+$reasons; }部分候选路径无法检查（不能确认 '$cval' 已全部消失）"
          fi ;;
        missing)
          found=0; unreadable=0
          for p in ${PATHS[@]+"${PATHS[@]}"}; do
            if ! path_readable "$REPO" "$tc" "$p"; then unreadable=1; continue; fi
            text=$(git -C "$REPO" show "$tc:$p" 2>/dev/null || true)
            if printf '%s' "$text" | grep -qF -- "$cval"; then
              found=1
              break
            fi
          done
          if [ "$found" != "1" ]; then
            if [ "$unreadable" = "1" ]; then
              any_unknown=1
              reasons="${reasons:+$reasons; }部分候选路径无法检查（不能确认 '$cval' 是否出现）"
            else
              any_bad=1
              reasons="${reasons:+$reasons; }所有候选路径均缺 '$cval'"
            fi
          fi ;;
      esac
    fi
    ci=$((ci + 1))
  done

  if [ "$any_bad" = "1" ]; then
    CHECK_STATUS="BAD"
    CHECK_REASON="判据未满足（缺陷特征仍存在）：$reasons"
  elif [ "$any_unknown" = "1" ]; then
    CHECK_STATUS="UNKNOWN"
    CHECK_REASON="部分路径/判据无法检查：$reasons"
  else
    CHECK_STATUS="GOOD"
    CHECK_REASON="所有判据均已满足（缺陷特征全部消失）"
  fi
  return 0
}

# 静态判据/自动判据：检查单个版本。
check_version() {
  local tag="$1" tc
  tc=$(git -C "$REPO" rev-parse --verify --quiet "${tag}^{commit}") || {
    CHECK_STATUS="UNKNOWN"; CHECK_REASON="tag 无法解析为 commit"; return 0; }

  if [ -n "$RUNCMD" ]; then
    run_criterion "$REPO" "$tc" "$RUNCMD"
    return 0
  fi

  if [ "$AUTO_MODE" = "1" ]; then
    check_auto_version "$tc"
    CHECK_STATUS="UNKNOWN"
    CHECK_REASON="自动判据仅比较代码片段（${CHECK_AUTO_STATUS}: ${AUTO_DETAIL}），不能证明缺陷已修复或仍存在"
    return 0
  fi

  check_static_version "$tc"
  return 0
}

# --- 逐版本判定（结果按 tag 缓存；跨发布线共享，不重复执行判据）---------------
VERDICT_CACHE="$CACHE_DIR/verdict.tsv"
: > "$VERDICT_CACHE"
CHECKED=0

vstatus_of() {
  case "$1" in
    BAD)  printf 'VERIFIED_BAD\n' ;;
    GOOD) printf 'VERIFIED_GOOD\n' ;;
    *)    printf 'UNKNOWN\n' ;;
  esac
}

evaluate_tag() {
  local tag="$1" cached st rsn auto rest
  cached=$(awk -F'\t' -v t="$tag" '$1 == t { print $2 "\t" $3 "\t" $4; found=1; exit } END { if (!found) exit 1 }' "$VERDICT_CACHE" 2>/dev/null || true)
  if [ -n "$cached" ]; then
    st=${cached%%$'\t'*}
    rest=${cached#*$'\t'}
    rsn=${rest%%$'\t'*}
    auto=${rest#*$'\t'}
    CHECK_STATUS="$st"
    CHECK_REASON="$rsn"
    CHECK_AUTO_STATUS="$auto"
    return 0
  fi
  check_version "$tag"
  CHECK_REASON=$(printf '%s' "$CHECK_REASON" | tr '\n\t' '  ')
  [ "$AUTO_MODE" = "1" ] || CHECK_AUTO_STATUS=""
  printf '%s\t%s\t%s\t%s\n' "$tag" "$CHECK_STATUS" "$CHECK_REASON" "$CHECK_AUTO_STATUS" >> "$VERDICT_CACHE"
  CHECKED=$((CHECKED + 1))
  return 0
}

printf '\n=== 逐版本判定 ===\n'
RESULT_DIR="$TMPROOT/results"
mkdir -p "$RESULT_DIR"
_li=1
while [ "$_li" -le "$DR_LINE_COUNT" ]; do
  _rf="$RESULT_DIR/line_$_li.tsv"
  : > "$_rf"
  if [ "$DR_LINE_COUNT" != "1" ]; then
    printf -- '--- 发布线 %s ---\n' "$_li"
  fi
  while IFS=$'\t' read -r _tag _commit _date; do
    [ -n "$_tag" ] || continue
    evaluate_tag "$_tag"
    _vs=$(vstatus_of "$CHECK_STATUS")
    printf '%s\t%s\t%s\t%s\n' "$_tag" "$_vs" "$CHECK_REASON" "${CHECK_AUTO_STATUS:-}" >> "$_rf"
    if [ "$AUTO_MODE" = "1" ]; then
      printf '  %-20s 代码比较=%s（自动判据仅供参考，不作为缺陷状态结论）\n' "$_tag" "${CHECK_AUTO_STATUS:-UNKNOWN}"
      printf '      依据: %s\n' "$CHECK_REASON"
    else
      case "$_vs" in
        VERIFIED_BAD)  printf '  %-20s 仍有 bug（VERIFIED_BAD）\n' "$_tag" ;;
        VERIFIED_GOOD) printf '  %-20s 已修复（VERIFIED_GOOD）\n' "$_tag" ;;
        *)             printf '  %-20s 无法判断（UNKNOWN）\n' "$_tag" ;;
      esac
      printf '      依据: %s\n' "$CHECK_REASON"
    fi
  done < "$SEQ_TMP/line_$_li.tsv"
  _li=$((_li+1))
done

# 把一条发布线的判定结果归约成归因字段。
# 只有以下条件同时成立才输出 FIX_VERSION：
#   * 首个 VERIFIED_GOOD 之前的所有版本都是 VERIFIED_BAD（无 UNKNOWN 缺口）；
#   * 任何 GOOD 之后都没有 VERIFIED_BAD（无回归 / 非单调）。
analyze_results() {
  local rf="$1"
  AL_FIX_VERSION=""; AL_STATUS=""; AL_EARLIEST_GOOD=""; AL_LAST_BAD=""
  AL_UNKNOWN_GAP=""; AL_FIX_RANGE=""; AL_STILL_BROKEN=""; AL_REGRESSION="no"
  AL_REGRESSION_VERSIONS=""; AL_TABLE=""
  AL_AUTO_TABLE=""; AL_AUTO_EARLIEST_CHANGED=""
  local tag st _reason _auto idx=0 eg="" eg_idx=-1 any_good=0 regression=0
  local last_bad_all="" all_unknown=""

  while IFS=$'\t' read -r tag st _reason _auto; do
    [ -n "$tag" ] || continue
    AL_TABLE="${AL_TABLE}${tag}=${st},"
    if [ -n "${_auto:-}" ]; then
      AL_AUTO_TABLE="${AL_AUTO_TABLE}${tag}=${_auto},"
      if [ -z "$AL_AUTO_EARLIEST_CHANGED" ] && [ "$_auto" = "CHANGED" ]; then
        AL_AUTO_EARLIEST_CHANGED="$tag"
      fi
    fi
    case "$st" in
      VERIFIED_GOOD)
        if [ -z "$eg" ]; then eg="$tag"; eg_idx=$idx; fi
        any_good=1
        ;;
      VERIFIED_BAD)
        last_bad_all="$tag"
        if [ "$any_good" = "1" ]; then
          regression=1
          AL_REGRESSION_VERSIONS="${AL_REGRESSION_VERSIONS:+$AL_REGRESSION_VERSIONS, }$tag"
        fi
        ;;
      UNKNOWN)
        all_unknown="${all_unknown:+$all_unknown, }$tag"
        ;;
    esac
    idx=$((idx+1))
  done < "$rf"

  AL_EARLIEST_GOOD="$eg"
  AL_LAST_BAD="$last_bad_all"
  [ "$regression" = "1" ] && AL_REGRESSION="yes"

  local last_bad_before="" gap=""
  if [ -n "$eg" ]; then
    idx=0
    while IFS=$'\t' read -r tag st _reason; do
      [ -n "$tag" ] || continue
      [ "$idx" -ge "$eg_idx" ] && break
      case "$st" in
        VERIFIED_BAD) last_bad_before="$tag" ;;
        UNKNOWN) gap="${gap:+$gap, }$tag" ;;
      esac
      idx=$((idx+1))
    done < "$rf"
    AL_UNKNOWN_GAP="$gap"
    if [ -n "$last_bad_before" ]; then
      AL_FIX_RANGE="${last_bad_before}..${eg}"
    else
      AL_FIX_RANGE="${eg}"
    fi
  else
    AL_UNKNOWN_GAP="$all_unknown"
  fi

  if [ "$regression" = "1" ]; then
    AL_STATUS="REGRESSION"
  elif [ -z "$eg" ]; then
    AL_STATUS="NO_VERIFIED_GOOD"
  elif [ -z "$last_bad_before" ]; then
    AL_STATUS="NO_VERIFIED_BAD"
  elif [ -n "$gap" ]; then
    AL_STATUS="UNKNOWN_GAP"
  else
    AL_STATUS="VERIFIED"
    AL_FIX_VERSION="$eg"
    AL_STILL_BROKEN="$last_bad_before"
  fi

  # 自动判据只做了代码比较：无论变化与否都不能声称缺陷状态已验证。
  if [ "$AUTO_MODE" = "1" ]; then
    AL_STATUS="HEURISTIC_ONLY"
    AL_FIX_VERSION=""
    AL_FIX_RANGE=""
    AL_EARLIEST_GOOD=""
    AL_LAST_BAD=""
    AL_UNKNOWN_GAP=""
    AL_STILL_BROKEN=""
    AL_REGRESSION="no"
    AL_REGRESSION_VERSIONS=""
  fi
  return 0
}

# 输出的是“无法唯一确定”时的原因（FIX_VERSION 为空时调用）
explain_unverified() {
  case "$1" in
    UNKNOWN_GAP)
      warn "存在 UNKNOWN 版本（${AL_UNKNOWN_GAP}）—— 无法证明这期间缺陷仍然存在，"
      warn "因此不把 $AL_EARLIEST_GOOD 作为确定的 FIX_VERSION；可能的修复区间: $AL_FIX_RANGE" ;;
    REGRESSION)
      warn "缺陷状态非单调：GOOD 之后又出现 VERIFIED_BAD（${AL_REGRESSION_VERSIONS}）—— 缺陷发生回归，"
      warn "不能假设首次修复后永远保持良好，因此不输出唯一 FIX_VERSION" ;;
    NO_VERIFIED_BAD)
      warn "首个已判定修复的版本（${AL_EARLIEST_GOOD:-无}）之前没有已验证的坏版本基线"
      warn "（UNKNOWN/GOOD 基线无法证明缺陷曾存在），不输出 FIX_VERSION" ;;
    NO_VERIFIED_GOOD)
      warn "版本序列中没有任何 VERIFIED_GOOD —— 不能确认缺陷已消失" ;;
    HEURISTIC_ONLY)
      warn "自动判据只比较代码片段是否变化（UNCHANGED/CHANGED），不能证明缺陷仍存在或已修复"
      warn "因此 ATTRIBUTION_STATUS=HEURISTIC_ONLY，不输出 FIX_VERSION"
      warn "请提供 --contains / --sym / --missing / --run-cmd（多路径可用 --*-path PATH=VALUE）重新判定" ;;
    *)
      warn "无法唯一确定首次修复版本（ATTRIBUTION_STATUS=${AL_STATUS}）" ;;
  esac
}

# 判定结果里出现 UNKNOWN 时的统一提示
warn_unknown_present() {
  local rf="$1" unk
  [ "$AUTO_MODE" = "1" ] && return 0
  unk=$(awk -F'\t' '$2 == "UNKNOWN" { printf "%s%s", sep, $1; sep=" " } END { print "" }' "$rf")
  [ -n "${unk// /}" ] || return 0
  warn "以下版本无法判断（UNKNOWN）：${unk}"
  warn "UNKNOWN **不等于** 已修复 —— 判据命令返回了非预期退出码，通常意味着"
  warn "构建环境异常（缺编译器 / 缺依赖 / 测试跑不起来），而不是 bug 被修好了。"
  warn "请修好判据命令或补齐环境后重跑。"
  return 0
}

if [ "$DR_LINE_COUNT" = "1" ]; then
  analyze_results "$RESULT_DIR/line_1.tsv"
  TOP_FIX="$AL_FIX_VERSION"
  printf '\nVERSION_TABLE=\n%s\n' "$AL_TABLE"
  printf 'ATTRIBUTION_STATUS=%s\n' "$AL_STATUS"
  printf 'FIX_VERSION=%s\n' "$AL_FIX_VERSION"
  [ -n "$AL_FIX_RANGE" ] && printf 'FIX_VERSION_RANGE=%s\n' "$AL_FIX_RANGE"
  printf 'EARLIEST_VERIFIED_GOOD=%s\n' "$AL_EARLIEST_GOOD"
  printf 'LAST_VERIFIED_BAD=%s\n' "$AL_LAST_BAD"
  printf 'UNKNOWN_GAP=%s\n' "$AL_UNKNOWN_GAP"
  printf 'REGRESSION=%s\n' "$AL_REGRESSION"
  [ -n "$AL_REGRESSION_VERSIONS" ] && printf 'REGRESSION_VERSIONS=%s\n' "$AL_REGRESSION_VERSIONS"
  if [ "$AUTO_MODE" = "1" ]; then
    printf 'AUTO_CRITERION=HEURISTIC_ONLY\n'
    printf 'AUTO_TABLE=%s\n' "$AL_AUTO_TABLE"
    [ -n "$AL_AUTO_EARLIEST_CHANGED" ] && printf 'AUTO_EARLIEST_CHANGED=%s\n' "$AL_AUTO_EARLIEST_CHANGED"
  fi
  printf 'CHECKED=%s\n' "$CHECKED"

  warn_unknown_present "$RESULT_DIR/line_1.tsv"

  if [ "$AL_STATUS" = "VERIFIED" ]; then
    printf 'STILL_BROKEN_BEFORE=%s\n' "$AL_STILL_BROKEN"
    cat <<EOS

解读：这个 bug 在 **$AL_FIX_VERSION** 被修好；**$AL_STILL_BROKEN** 仍有问题。
下一步：用 collect.sh 在 [$AL_STILL_BROKEN .. $AL_FIX_VERSION] 这个**更窄的区间**上取证，
      锁定具体是哪次提交做的修改。
      bash collect.sh <repo> $AL_STILL_BROKEN $AL_FIX_VERSION --path <file> --range <s>,<e> ...
EOS
  else
    explain_unverified "$AL_STATUS"
    if [ "$AUTO_MODE" != "1" ]; then
      warn "在给出的版本区间内没找到可确认的\"bug 消失\"转变点。可能原因："
      warn "  1) 判据不对（文本/符号选错了）—— 换判据重试"
      warn "  2) 修复发生在好版本之后的某个提交（但尚未发版）"
      warn "  3) 修复在好版本里，但不在 --path 指定的文件里 —— 去掉 --path 用 --all-versions 重查"
      [ -n "$AL_UNKNOWN_GAP" ] && warn "  4) 有版本处于 UNKNOWN 状态 —— 不能排除修复其实已发生"
    fi
  fi
else
  _li=1
  while [ "$_li" -le "$DR_LINE_COUNT" ]; do
    analyze_results "$RESULT_DIR/line_$_li.tsv"
    _tip=$(cut -f1 "$SEQ_TMP/line_$_li.tip" 2>/dev/null | head -1)
    _seq=$(cut -f1 "$SEQ_TMP/line_$_li.tsv" | awk '{ printf "%s%s", sep, $0; sep=" " } END { print "" }')
    printf '\n=== 发布线 %s 归因（tip %s）===\n' "$_li" "${_tip:-?}"
    printf 'LINE_%s_TAG_SEQUENCE=%s\n' "$_li" "$_seq"
    printf 'LINE_%s_VERSION_TABLE=%s\n' "$_li" "$AL_TABLE"
    printf 'LINE_%s_ATTRIBUTION_STATUS=%s\n' "$_li" "$AL_STATUS"
    printf 'LINE_%s_FIX_VERSION=%s\n' "$_li" "$AL_FIX_VERSION"
    [ -n "$AL_FIX_RANGE" ] && printf 'LINE_%s_FIX_VERSION_RANGE=%s\n' "$_li" "$AL_FIX_RANGE"
    printf 'LINE_%s_EARLIEST_VERIFIED_GOOD=%s\n' "$_li" "$AL_EARLIEST_GOOD"
    printf 'LINE_%s_LAST_VERIFIED_BAD=%s\n' "$_li" "$AL_LAST_BAD"
    printf 'LINE_%s_UNKNOWN_GAP=%s\n' "$_li" "$AL_UNKNOWN_GAP"
    printf 'LINE_%s_REGRESSION=%s\n' "$_li" "$AL_REGRESSION"
    [ -n "$AL_REGRESSION_VERSIONS" ] && printf 'LINE_%s_REGRESSION_VERSIONS=%s\n' "$_li" "$AL_REGRESSION_VERSIONS"
    [ -n "$AL_STILL_BROKEN" ] && printf 'LINE_%s_STILL_BROKEN_BEFORE=%s\n' "$_li" "$AL_STILL_BROKEN"
    if [ "$AUTO_MODE" = "1" ]; then
      printf 'LINE_%s_AUTO_CRITERION=HEURISTIC_ONLY\n' "$_li"
      printf 'LINE_%s_AUTO_TABLE=%s\n' "$_li" "$AL_AUTO_TABLE"
      [ -n "$AL_AUTO_EARLIEST_CHANGED" ] && printf 'LINE_%s_AUTO_EARLIEST_CHANGED=%s\n' "$_li" "$AL_AUTO_EARLIEST_CHANGED"
    fi
    warn_unknown_present "$RESULT_DIR/line_$_li.tsv"
    _li=$((_li+1))
  done
  TOP_FIX=""
  printf '\nATTRIBUTION_STATUS=MULTIPLE_RELEASE_LINES\n'
  printf 'FIX_VERSION=\n'
  if [ "$AUTO_MODE" = "1" ]; then printf 'AUTO_CRITERION=HEURISTIC_ONLY\n'; fi
  printf 'CHECKED=%s\n' "$CHECKED"
  warn "该修复涉及多条发布线（见上方 LINE_* 字段）。不同发布线的版本不可互相比较，"
  warn "请按用户实际使用的发布线选择对应结果。"
fi

if [ -z "${TOP_FIX:-}" ]; then
  # --- 最新代码上还有没有这个问题？ -------------------------------------------
  # 最新代码上可能没有 tag，版本序列判完也不能推断最新代码的状态，
  # 所以对 GOOD_SHA 单独判一次。
  evaluate_tag "$GOOD_SHA"
  # LATEST_STATUS 的机器契约保持 BAD/GOOD/UNKNOWN（与 report.sh 一致）
  case "$CHECK_STATUS" in
    BAD)  HEAD_STATUS="BAD" ;;
    GOOD) HEAD_STATUS="GOOD" ;;
    *)    HEAD_STATUS="UNKNOWN" ;;
  esac
  HEAD_REASON="$CHECK_REASON"
  printf 'LATEST_STATUS=%s\n' "$HEAD_STATUS"
  printf 'LATEST_COMMIT=%s\n' "$GOOD_SHA"

  if [ "$HEAD_STATUS" = "BAD" ]; then
    cat <<EOS

结论：**最新代码上这个问题仍然存在**（${GOOD_SHA}）。
      判据结果：$HEAD_REASON
      因此无法给出"修复版本"—— 它还没有被修好。
EOS
    if [ -x "$HERE/report.sh" ]; then
      DR_REPORT_ERROR_FILE="${DR_ERROR_FILE:-}" \
      DR_REPORT_PATHS="$(IFS=' '; printf '%s' "${PATHS[*]:-}")" \
      DR_REPORT_RANGE="$RANGE" \
      DR_REPORT_BAD_REF="$BAD_REF" \
      DR_REPORT_LATEST="$GOOD_SHA" \
      DR_REPORT_RUN_CMD="$RUNCMD" \
      DR_REPORT_CRITERIA="${CONTAINS_VALID}${MISSING_VALID}${SYMS_VALID}" \
      bash "$HERE/report.sh" "$REPO" || true
    fi
  elif [ "$HEAD_STATUS" = "UNKNOWN" ]; then
    warn "最新代码（${GOOD_SHA}）**无法判断**该问题是否已修复：$HEAD_REASON"
    warn "不能据此下结论说「已修复」或「仍存在」。"
  fi
fi
