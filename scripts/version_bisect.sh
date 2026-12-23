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
#   --path PATH        出错文件（可多次，全部检查）
#   --range S,E        出错行范围（基于坏版本）
#   --sym SYM          符号：文件中不再含它视为已修复（可多次）
#   --contains TEXT    文本：文件中不再含它视为已修复（可多次）
#   --missing TEXT     文本：文件中开始含它视为已修复（可多次，AND）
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
# 机器可读输出：
#   RELEASE_LINE_COUNT / TAG_SEQUENCE 或 LINE_<i>_TAG_SEQUENCE
#   VERSION_TABLE=<tag>=<status>,...
#   ATTRIBUTION_STATUS=VERIFIED|UNKNOWN_GAP|NO_VERIFIED_BAD|NO_VERIFIED_GOOD|REGRESSION|MULTIPLE_RELEASE_LINES
#   FIX_VERSION / FIX_VERSION_RANGE / EARLIEST_VERIFIED_GOOD / LAST_VERIFIED_BAD /
#   UNKNOWN_GAP / REGRESSION / REGRESSION_VERSIONS / STILL_BROKEN_BEFORE / CHECKED
#   多发布线时逐线输出 LINE_<i>_* 字段，顶层 FIX_VERSION 为空。
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$HERE/lib.sh"

REPO=""; BAD_REF=""; GOOD_REF=""
PATHS=(); SYMS=(); CONTAINS=(); MISSING=(); RUNCMD=""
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
    --sym)        SYMS+=("${2:-}"); shift 2 ;;
    --sym=*)      SYMS+=("${1#*=}"); shift ;;
    --contains)   CONTAINS+=("${2:-}"); shift 2 ;;
    --contains=*) CONTAINS+=("${1#*=}"); shift ;;
    --missing)    MISSING+=("${2:-}"); shift 2 ;;
    --missing=*)  MISSING+=("${1#*=}"); shift ;;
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
for i in "${!PATHS[@]}"; do PATHS[$i]=$(rel_path "$REPO" "${PATHS[$i]}"); done

# 判据命令的截止时间。校验集中在 criterion_timeout 里：
# 显式参数、环境变量 DR_CRITERION_TIMEOUT 哪个非法都**报错**而不是悄悄用默认值 ——
# 用户以为设了 10 秒结果跑满 300 秒，比报错更难察觉。
CRIT_TIMEOUT=$(criterion_timeout "$CRIT_TIMEOUT") \
  || die "--timeout / 环境变量 DR_CRITERION_TIMEOUT 非法（详见上方错误信息）"

# --run-cmd 与静态判据不能混用：两者的"GOOD"定义不同（一个是命令退出码，
# 一个是内容比对），混在一起时"修复版本"的含义取决于实现细节，
# 属于"看起来确定、实际上不确定"的危险组合 —— 直接报错让用户选一个。
HAS_STATIC=0
{ [ "${#CONTAINS[@]}" -gt 0 ] || [ "${#SYMS[@]}" -gt 0 ] || [ "${#MISSING[@]}" -gt 0 ]; } && HAS_STATIC=1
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
# 自动判据（若用户没给显式判据）：从坏版本的出错文件/行范围提取内容，
# 检查该内容在每个版本里是否还在 —— 还在 = bug 还在。
AUTO_CONTENT=""
# 判据有效性校验的结果（每行一个判据文本）。
CONTAINS_VALID=""
MISSING_VALID=""
SYMS_VALID=""

if [ "${#PATHS[@]}" -gt 0 ]; then
  # 判据在任一候选路径的坏版本中存在即有效
  for p in "${PATHS[@]}"; do
    BADTEXT=$(git -C "$REPO" show "$BAD_SHA:$p" 2>/dev/null || true)
    [ -n "$BADTEXT" ] || continue
    for c in ${CONTAINS[@]+"${CONTAINS[@]}"}; do
      printf '%s' "$CONTAINS_VALID" | grep -qxF -- "$c" && continue
      if printf '%s' "$BADTEXT" | grep -qF -- "$c"; then
        CONTAINS_VALID="$CONTAINS_VALID$c
"
      fi
    done
    for m in ${MISSING[@]+"${MISSING[@]}"}; do
      printf '%s' "$MISSING_VALID" | grep -qxF -- "$m" && continue
      if ! printf '%s' "$BADTEXT" | grep -qF -- "$m"; then
        MISSING_VALID="$MISSING_VALID$m
"
      fi
    done
    for s in ${SYMS[@]+"${SYMS[@]}"}; do
      printf '%s' "$SYMS_VALID" | grep -qxF -- "$s" && continue
      if printf '%s' "$BADTEXT" | grep -qF -- "$s"; then
        SYMS_VALID="$SYMS_VALID$s
"
      fi
    done
  done
  # 报告被忽略的判据（逐个说清楚为什么）
  for c in ${CONTAINS[@]+"${CONTAINS[@]}"}; do
    printf '%s' "$CONTAINS_VALID" | grep -qxF -- "$c" || {
      warn "--contains '$c' 在坏版本中就不存在，不能用于判定「该内容已消失」，已忽略"
      warn "              请改用坏版本里**确实存在**的报错现场文本（如报错那一行代码）"
    }
  done
  for m in ${MISSING[@]+"${MISSING[@]}"}; do
    printf '%s' "$MISSING_VALID" | grep -qxF -- "$m" || {
      warn "--missing '$m' 在坏版本中就存在，不能用于判定「补上了缺失的东西」，已忽略"
    }
  done
  for s in ${SYMS[@]+"${SYMS[@]}"}; do
    printf '%s' "$SYMS_VALID" | grep -qxF -- "$s" || {
      warn "--sym '$s' 在坏版本中就不存在，不能用于判定「该符号已消失」，已忽略"
    }
  done
fi

if [ -z "$RUNCMD" ] && [ "${#CONTAINS[@]}" -eq 0 ] && [ -z "$MISSING_VALID" ] && [ -z "$SYMS_VALID" ]; then
  # 显式判据全部无效时直接报错，不能静默退回自动判据
  if [ "${#CONTAINS[@]}" -gt 0 ] || [ "${#MISSING[@]}" -gt 0 ] || [ "${#SYMS[@]}" -gt 0 ]; then
    die "提供的判据全部无效（在坏版本中已存在/不存在），且没有可用的自动判据。
      正确用法：
        --contains / --sym  → 给坏版本里**确实存在**的报错现场文本或符号
        --missing           → 给坏版本里**不存在**、修复后才有的内容
      可先用 git -C <repo> show <坏版本>:<文件> 确认判据文本确实存在于坏版本。"
  fi
  # 没给任何显式判据 —— 这时才用自动判据（需要 --path）。
  if [ "${#PATHS[@]}" -gt 0 ]; then
    p="${PATHS[0]}"
    if [ -n "${RANGE:-}" ]; then
      s=${RANGE%%,*}; e=${RANGE##*,}
      AUTO_CONTENT=$(git -C "$REPO" show "$BAD_SHA:$p" 2>/dev/null | sed -n "${s},${e}p" | head -5)
    else
      AUTO_CONTENT=$(git -C "$REPO" show "$BAD_SHA:$p" 2>/dev/null | head -20)
    fi
    [ -n "$AUTO_CONTENT" ] && note "未给显式判据，自动采用「坏版本中该文件的内容是否仍在」作为判据"
  fi
fi
if [ -z "$RUNCMD" ] && [ -z "$CONTAINS_VALID" ] && [ -z "$MISSING_VALID" ] && [ -z "$SYMS_VALID" ] \
   && [ -z "$AUTO_CONTENT" ]; then
  die "没有任何判据可用。请给 --contains / --missing / --sym / --run-cmd 之一，或给 --path（自动判据需要它）。"
fi

# --- 三态判定 -----------------------------------------------------------------
# 状态：BAD（缺陷仍在）/ GOOD（缺陷已消失）/ UNKNOWN（无法判断）
# 全局变量承载判定结果：
#   CHECK_STATUS   —— 单个版本的判定结果
#   CHECK_REASON   —— 人类可读的原因
#   RUN_COUNT      —— --run-cmd 被执行的次数（回归测试用来验证"每个 tag 只跑一次"）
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
  # 文件不存在 —— 区分"被删除/重命名"与"真的读不出来"。
  # 这两种情况都**不能**等同于"bug 已修复" —— 文件没了不代表缺陷没了。
  local del ren
  del=$(git -C "$repo" log --diff-filter=D --name-only --format='' -1 "$sha" -- "$p" 2>/dev/null | head -1)
  if [ -n "$del" ]; then
    PATH_UNREADABLE_REASON="文件在版本 $sha 之前已被删除"
    return 1
  fi
  ren=$(git -C "$repo" log --diff-filter=R -M --name-status --format='' -1 "$sha" 2>/dev/null | head -1)
  if [ -n "$ren" ]; then
    PATH_UNREADABLE_REASON="文件在版本 $sha 之前被重命名（${ren}）"
    return 1
  fi
  PATH_UNREADABLE_REASON="文件在版本 $sha 中不存在或无法读取"
  return 1
}

# 在 worktree 里跑用户命令，按三态约定解释退出码。
#   0 → BAD；1 → GOOD；125 → UNKNOWN；其它非 0 → UNKNOWN
#
# 超时保护：判据命令可能永远不返回（等网络、等 stdin、跑不完的测试、
# 起了守护进程）。没有截止时间时 bisect 会一直挂在那个提交上 ——
# 整个取证流程看起来"卡死"。所以走 dr_run_criterion（带进程组 kill）。
# 超时**归入 UNKNOWN**，绝不当成 GOOD —— "没能判断" ≠ "缺陷已消失"。
run_criterion() {
  local repo="$1" sha="$2" cmd="$3"
  local WT TMPV
  TMPV=$(mktmpdir)
  WT="$TMPV/wt"
  if ! git -C "$repo" worktree add --detach "$WT" "$sha" >/dev/null 2>&1; then
    rm -rf "$TMPV" 2>/dev/null || true
    CHECK_STATUS="UNKNOWN"
    CHECK_REASON="worktree 创建失败（无法在该版本上执行判据命令）"
    return 0
  fi
  DR_ACTIVE_WT="$WT"
  RUN_COUNT=$((RUN_COUNT+1))
  set +e
  # 注意：dr_run_criterion 的**返回值恒为 0** —— 判据的真实退出码在
  # DR_CRIT_RAW_RC 里，全局变量传出。拿 $? 当退出码会永远得到 0，
  # 于是每个版本都被判成 BAD（"缺陷仍在"）—— 一个看起来能跑、
  # 结论却全错的故障。
  dr_run_criterion "$WT" "$cmd" "$CRIT_TIMEOUT" >"$TMPV/run.out" 2>&1
  rc="$DR_CRIT_RAW_RC"
  set -e
  git -C "$repo" worktree remove --force "$WT" >/dev/null 2>&1 || true
  DR_ACTIVE_WT=""
  # 先把输出摘出来，再删临时目录（错误信息里要引用它）
  local out_head=""
  if [ -s "$TMPV/run.out" ]; then
    out_head=$(sed 's/^/          /' "$TMPV/run.out" 2>/dev/null | head -n 10)
  fi
  rm -rf "$TMPV" 2>/dev/null || true

  # 超时 → UNKNOWN（不是 BAD 也不是 GOOD）
  if [ "$DR_CRIT_TIMED_OUT" = "yes" ]; then
    CHECK_STATUS="UNKNOWN"
    CHECK_REASON="判据命令超时（超过 ${CRIT_TIMEOUT} 秒）—— 视为无法判断; 超时不是缺陷已消失，不能当成已修复; 输出: $out_head"
    return 0
  fi

  case "$rc" in
    0)   CHECK_STATUS="BAD";    CHECK_REASON="判据命令返回 0（缺陷仍存在）" ;;
    1)   CHECK_STATUS="GOOD";   CHECK_REASON="判据命令返回 1（缺陷已消失）" ;;
    125) CHECK_STATUS="UNKNOWN"; CHECK_REASON="判据命令返回 125（显式跳过：该版本无法判断）" ;;
    *)   CHECK_STATUS="UNKNOWN"
          # 原因里不能有换行（要写进 TSV 缓存）—— 用 "; " 连接
          CHECK_REASON="判据命令返回 ${rc}（非 0/1/125）—— 视为无法判断; 约定: 0=BAD(缺陷仍在) 1=GOOD(缺陷已消失) 125=UNKNOWN(跳过); 非预期退出码通常意味着构建环境异常（缺编译器/缺依赖），不能当成已修复; 输出: $out_head" ;;
  esac
  return 0
}

# 静态判据：检查单个版本。
# 多路径 → 汇总（任一路径仍含缺陷 = BAD；全部不含量 = GOOD；不可读 = UNKNOWN）
# 多判据 → 与关系（全部满足才 GOOD）
check_version() {
  local tag="$1" tc
  tc=$(git -C "$REPO" rev-parse --verify --quiet "${tag}^{commit}") || {
    CHECK_STATUS="UNKNOWN"; CHECK_REASON="tag 无法解析为 commit"; return 0; }

  # ① 命令判据（与静态判据互斥，已在参数解析时保证）
  if [ -n "$RUNCMD" ]; then
    run_criterion "$REPO" "$tc" "$RUNCMD"
    return 0
  fi

  # 静态判据逐路径检查并累计结果；reasons 用 "; " 连接以保持单行 TSV
  local any_bad=0 any_unknown=0 reasons=""
  local p text
  for p in ${PATHS[@]+"${PATHS[@]}"}; do
    if ! path_readable "$REPO" "$tc" "$p"; then
      any_unknown=1
      reasons="${reasons:+$reasons; }$p: $PATH_UNREADABLE_REASON"
      continue
    fi
    text=$(git -C "$REPO" show "$tc:$p" 2>/dev/null || true)

    # --contains：文本还在 = 仍有 bug
    if [ -n "$CONTAINS_VALID" ]; then
      local c
      while IFS= read -r c; do
        [ -n "$c" ] || continue
        if printf '%s' "$text" | grep -qF -- "$c"; then
          any_bad=1
          reasons="${reasons:+$reasons; }$p 仍含 '$c'"
        fi
      done <<< "$CONTAINS_VALID"
    fi
    # --sym：符号还在 = 仍有 bug
    if [ -n "$SYMS_VALID" ]; then
      local s sym_found=0
      while IFS= read -r s; do
        [ -n "$s" ] || continue
        if printf '%s' "$text" | grep -qF -- "$s"; then
          sym_found=1
          reasons="${reasons:+$reasons; }$p 仍含符号 '$s'"
        fi
      done <<< "$SYMS_VALID"
      [ "$sym_found" = "1" ] && any_bad=1
    fi
    # --missing：内容**全部**出现 = 已修复；缺任意一个 = 仍有 bug（AND 语义）
    if [ -n "$MISSING_VALID" ]; then
      local m missing_cnt=0 missing_total=0
      while IFS= read -r m; do
        [ -n "$m" ] || continue
        missing_total=$((missing_total+1))
        if ! printf '%s' "$text" | grep -qF -- "$m"; then
          missing_cnt=$((missing_cnt+1))
        fi
      done <<< "$MISSING_VALID"
      if [ "$missing_total" -gt 0 ] && [ "$missing_cnt" -gt 0 ]; then
        any_bad=1
        reasons="${reasons:+$reasons; }$p 尚缺少 $missing_cnt/$missing_total 个 --missing 内容"
      fi
    fi
    # 自动判据：坏版本中该范围的内容与该版本是否一致。
    # 不能用"内容存在性"判定 —— 文件头部的 #include 等稳定行永远存在，
    # 修复只改中部几行时会被误判为"仍有 bug"。必须直接 diff 对比。
    if [ -z "$CONTAINS_VALID" ] && [ -z "$MISSING_VALID" ] && [ -z "$SYMS_VALID" ] && [ -n "$AUTO_CONTENT" ]; then
      local now
      if [ -n "${RANGE:-}" ]; then
        s=${RANGE%%,*}; e=${RANGE##*,}
        now=$(printf '%s' "$text" | sed -n "${s},${e}p")
      else
        now=$(printf '%s' "$text" | head -20)
      fi
      if [ "$(printf '%s' "$AUTO_CONTENT" | grep -c '')" -eq "$(printf '%s' "$now" | grep -c '')" ] \
         && [ "$AUTO_CONTENT" = "$now" ]; then
        any_bad=1
        reasons="${reasons:+$reasons; }$p 内容与坏版本完全一致（缺陷仍在）"
      fi
    fi
  done

  # 汇总
  if [ "$any_bad" = "1" ]; then
    CHECK_STATUS="BAD"
    CHECK_REASON="缺陷特征仍存在：$reasons"
  elif [ "$any_unknown" = "1" ]; then
    CHECK_STATUS="UNKNOWN"
    CHECK_REASON="部分路径无法检查：$reasons"
  else
    CHECK_STATUS="GOOD"
    CHECK_REASON="所有判据均已满足（缺陷特征全部消失）"
  fi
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
  local tag="$1" cached st rsn
  cached=$(awk -F'\t' -v t="$tag" '$1 == t { print $2 "\t" $3; found=1; exit } END { if (!found) exit 1 }' "$VERDICT_CACHE" 2>/dev/null || true)
  if [ -n "$cached" ]; then
    st=${cached%%$'\t'*}
    rsn=${cached#*$'\t'}
    CHECK_STATUS="$st"
    CHECK_REASON="$rsn"
    return 0
  fi
  check_version "$tag"
  CHECK_REASON=$(printf '%s' "$CHECK_REASON" | tr '\n\t' '  ')
  printf '%s\t%s\t%s\n' "$tag" "$CHECK_STATUS" "$CHECK_REASON" >> "$VERDICT_CACHE"
  CHECKED=$((CHECKED+1))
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
    printf '%s\t%s\t%s\n' "$_tag" "$_vs" "$CHECK_REASON" >> "$_rf"
    case "$_vs" in
      VERIFIED_BAD)  printf '  %-20s 仍有 bug（VERIFIED_BAD）\n' "$_tag" ;;
      VERIFIED_GOOD) printf '  %-20s 已修复（VERIFIED_GOOD）\n' "$_tag" ;;
      *)             printf '  %-20s 无法判断（UNKNOWN）\n' "$_tag" ;;
    esac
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
  local tag st idx=0 eg="" eg_idx=-1 any_good=0 regression=0
  local last_bad_all="" all_unknown=""

  while IFS=$'\t' read -r tag st _reason; do
    [ -n "$tag" ] || continue
    AL_TABLE="${AL_TABLE}${tag}=${st},"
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
    *)
      warn "无法唯一确定首次修复版本（ATTRIBUTION_STATUS=${AL_STATUS}）" ;;
  esac
}

# 判定结果里出现 UNKNOWN 时的统一提示
warn_unknown_present() {
  local rf="$1" unk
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
    warn "在给出的版本区间内没找到可确认的\"bug 消失\"转变点。可能原因："
    warn "  1) 判据不对（文本/符号选错了）—— 换判据重试"
    warn "  2) 修复发生在好版本之后的某个提交（但尚未发版）"
    warn "  3) 修复在好版本里，但不在 --path 指定的文件里 —— 去掉 --path 用 --all-versions 重查"
    [ -n "$AL_UNKNOWN_GAP" ] && warn "  4) 有版本处于 UNKNOWN 状态 —— 不能排除修复其实已发生"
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
    warn_unknown_present "$RESULT_DIR/line_$_li.tsv"
    _li=$((_li+1))
  done
  TOP_FIX=""
  printf '\nATTRIBUTION_STATUS=MULTIPLE_RELEASE_LINES\n'
  printf 'FIX_VERSION=\n'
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
