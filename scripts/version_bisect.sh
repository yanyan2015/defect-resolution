#!/usr/bin/env bash
# version_bisect.sh —— 在**版本维度**上定位"这个 bug 在哪个发布版本被修好"。
#
# 这是主场景的核心能力。commit 维度的取证（collect.sh）回答"哪次提交改的"，
# 而本脚本回答"哪个发布版本里 bug 消失了"——两者互为补充，且能互相印证。
#
# 为什么需要它：
#   用户通常只知道"v1.0.0 有 bug，v2.0.0 好了"。但从 v1.0.0 到 v2.0.0 之间
#   可能有几十个提交、多个中间版本，其中还夹着大量无关重构。
#   直接在 commit 区间上取证，范围大、噪音多。
#   而**版本序列是离散的、可逐个检查的** —— 这是一个天然的粗筛粒度。
#
# 用法：
#   version_bisect.sh <repo> <坏版本ref> [<好版本ref>|-] [选项]
#
# 好版本可以省略或写成 `-`，表示「不清楚问题是否已经修复」——
# 此时按**仓库最新代码**处理：逐个发布版本判定，并额外检查最新代码上
# 问题是否仍然存在。若最新版仍有该缺陷，会生成：
#   · 开源项目 → 可直接粘贴的社区 issue 草稿（含问题描述、影响版本、复现步骤）
#   · 私有项目 → 修改建议（含定位到的可疑代码、需要核对的点、建议的修复方向）
# 这些输出是**草稿**，需要人确认后再发出去 —— 脚本不会替你提交任何 issue。
#
# 选项：
#   --path PATH        出错文件（可多次）
#   --range S,E        出错行范围（基于坏版本）
#   --sym SYM          判据符号：文件里不再含它 → 视为已修复（可多次）
#   --contains TEXT    判据：文件里不再含这段文本 → 视为已修复（可多次）
#   --missing TEXT     判据：文件里**开始**含这段文本 → 视为已修复（可多次）
#   --run-cmd CMD      判据命令（三态约定，见下）
#   --timeout SEC     判据命令的截止时间（秒，默认 300）。超时 → UNKNOWN，
#                     并杀掉整棵进程树，防止判据卡死后取证流程挂死
#   --error-file FILE  报错原文（用于在「最新版仍未修复」时生成社区报告/修改建议）
#   --tag-list         只列出区间内的版本序列，不做判定
#   --all-versions     列出仓库所有发布版本（不限区间）
#
# 【判据返回码三态约定】（与 verify.sh 完全一致）
#   0   = BAD   缺陷仍然存在
#   1   = GOOD  缺陷已经消失
#   125 = UNKNOWN 当前环境/命令异常，无法判断
#   其它非 0 退出码 = UNKNOWN（**不能**当成 GOOD）
#
#   ⚠ --run-cmd 会**执行用户提供的 shell 命令**。命令返回非 0 可能只是
#     "编译器没装 / 依赖缺失 / 构建环境坏了"，而不是"bug 被修好了"。
#     所以只有明确的 1 才算 GOOD，其余一律 UNKNOWN。
#
# 【多路径判定语义】
#   多个 --path 会**全部检查**，再汇总：
#     · 任一路径仍含缺陷特征 → 整体 BAD
#     · 全部路径都不含 → GOOD
#     · 文件不存在 / 被重命名 / 对象读不出来 → UNKNOWN（不是"已修复"）
#
# 【多判据组合语义】
#   静态判据（--contains / --sym / --missing）之间是**与**关系：
#     所有静态判据都必须满足（缺陷特征全部消失 / 缺失内容全部出现）才判 GOOD；
#     任一判据仍成立 → BAD。
#   --missing 的多个值按**全部满足**（AND）判定。
#   --run-cmd 与静态判据**不能混用** —— 混用时语义不明确，直接报参数错误。
#
# 输出：
#   FIX_VERSION=<tag>          首个不再有 bug 的版本
#   STILL_BROKEN_BEFORE=<tag>  最后一个仍有 bug 的版本
#   LATEST_STATUS=<BAD|GOOD|UNKNOWN>  最新代码上该问题的状态（没找到 FIX_VERSION 时）
#   LATEST_COMMIT=<sha>        被判定的最新代码 commit
#   CHECKED=<n>                检查了几个版本
#   VERSION_TABLE              逐版本判定明细（TAG=BAD|GOOD|UNKNOWN）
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
    -h|--help)    sed -n '2,50p' "$0"; exit 0 ;;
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

# 判据命令的截止时间。写错（非法/非正数）时**明确报错**而不是悄悄用默认值 ——
# 用户以为设了 10 秒结果跑满 300 秒，比报错更难察觉。
if [ -n "$CRIT_TIMEOUT" ]; then
  case "$CRIT_TIMEOUT" in
    ''|*[!0-9]*) die "--timeout 必须是正整数秒数: '$CRIT_TIMEOUT'" ;;
  esac
  [ "$CRIT_TIMEOUT" -gt 0 ] || die "--timeout 必须大于 0: '$CRIT_TIMEOUT'"
fi
CRIT_TIMEOUT=$(criterion_timeout "$CRIT_TIMEOUT")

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

# --- 构造版本序列 -------------------------------------------------------------
# 只保留：祖先关系上位于 [BAD_SHA, GOOD_SHA] 区间内的 tag，按拓扑排序。
#
# 排序不用时间戳 —— 用 **first-parent 链** 的拓扑序（git log --first-parent
# --simplify-by-decoration 的逆序）。两个不同分支上的 tag 没有先后关系，
# 时间戳排序会把它们混成一串。
SEQ=""
while read -r tname tcommit; do
  [ -n "$tname" ] || continue
  if [ "$ALL_VERSIONS" = "1" ]; then
    SEQ="$SEQ $tname"
    continue
  fi
  # tag 必须在好版本（含）之前
  git -C "$REPO" merge-base --is-ancestor "$tcommit" "$GOOD_SHA" 2>/dev/null || continue
  # 且不在坏版本之前（坏版本及其祖先排除；坏版本本身保留）
  if git -C "$REPO" merge-base --is-ancestor "$tcommit" "$BAD_SHA" 2>/dev/null; then
    # tcommit 是坏版本的祖先 → 在坏版本之前，跳过（但坏版本本身若正好有 tag 要保留）
    [ "$(git -C "$REPO" rev-parse "$tcommit")" = "$BAD_SHA" ] && SEQ="$SEQ $tname"
    continue
  fi
  SEQ="$SEQ $tname"
done < <(list_tags "$REPO")

printf '=== 版本序列（%s → %s）===\n' "$BAD_REF" "$GOOD_REF"
if [ "$GOOD_UNKNOWN" = "1" ]; then
  printf '（未指定修复版本 —— 按仓库最新代码处理；若最新版仍有该缺陷，会生成下一步建议）\n'
fi
if [ -z "$SEQ" ]; then
  printf '（区间内没有任何发布标签）\n'
  printf 'TAG_SEQUENCE=\n'
  if [ "$TAGLIST_ONLY" = "1" ]; then exit 0; fi
  warn "该仓库在此区间无 tag，无法做版本维度判定。"
  warn "可能原因：项目用 release 分支发版、tag 命名不同、或区间内确实没有发版。"
  warn "替代方案：用分支/commit 作为版本锚点，或用 --all-versions 列出全部标签再确认范围。"
  exit 0
fi
printf '%s\n' "$SEQ" | tr ' ' '\n' | grep -v '^$' | while read -r t; do
  printf '  %-20s %s\n' "$t" "$(git -C "$REPO" log -1 --format='%ad  %s' --date=short "$t^{commit}" 2>/dev/null)"
done
printf 'TAG_SEQUENCE=%s\n' "$(printf '%s' "$SEQ" | sed 's/^ //')"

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
  # 校验判据时**遍历所有路径**：判据只要在**任一**路径的坏版本里存在就算有效。
  # （旧实现只看第一个路径 —— 多路径场景下会把有效判据误判为无效。）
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
  # 用户给了显式判据但**全部**被校验忽略 —— 必须报错退出。
  # 绝不能退回到自动判据：那会把"我给的判据是无效的"变成
  # "自动判据说 v2.0.0 修好了"，给出一个看似确定、实际毫无依据的 FIX_VERSION。
  # （旧实现正是这样：--sym 给了不存在的符号 → 判据被忽略 → 自动判据接管
  #   → 输出 FIX_VERSION=v2.0.0，用户拿到的是错误的升级建议。）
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
  # 先把输出摘出来，再删临时目录（错误信息里要引用它）
  local out_head=""
  if [ -s "$TMPV/run.out" ]; then
    out_head=$(sed 's/^/          /' "$TMPV/run.out" 2>/dev/null | head -n 10)
  fi
  rm -rf "$TMPV" 2>/dev/null || true

  # 超时 → UNKNOWN（不是 BAD 也不是 GOOD）
  if [ "$DR_CRIT_TIMED_OUT" = "yes" ]; then
    CHECK_STATUS="UNKNOWN"
    CHECK_REASON="判据命令超时（超过 ${CRIT_TIMEOUT} 秒）—— 视为无法判断; 超时不是"缺陷已消失"，不能当成已修复; 输出: $out_head"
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

  # ② 静态判据：逐路径检查，**不提前返回**（旧实现在第一个路径就 return，
  #    导致多路径时后面的文件根本没检查 —— 会把仍有缺陷的版本误判成已修复）。
  #
  #    reasons 用 "; " 连接（**不能**用换行）—— 它要写进 TSV 缓存文件，
  #    换行会把一行记录拆成多行，破坏下游解析。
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

# --- 逐版本判定（每个 tag 只判一次，结果进缓存）--------------------------------
printf '\n=== 逐版本判定 ===\n'
FIX_VERSION=""
STILL_BROKEN_BEFORE=""
CHECKED=0
UNKNOWN_SEEN=""
CACHE=$(mktmpdir)/verdict.tsv
: > "$CACHE"
trap 'rm -rf "$(dirname "$CACHE")"' EXIT

# 判定状态 → git bisect 语义（用于 --run-cmd 场景的对照说明）
for t in $SEQ; do
  CHECKED=$((CHECKED+1))
  check_version "$t"
  # 原因里的换行/制表符一律压掉 —— 缓存是 TSV，一行一条记录
  CHECK_REASON=$(printf '%s' "$CHECK_REASON" | tr '\n\t' '  ')
  printf '%s\t%s\t%s\n' "$t" "$CHECK_STATUS" "$CHECK_REASON" >> "$CACHE"
  case "$CHECK_STATUS" in
    BAD)    printf '  %-20s 仍有 bug\n' "$t"
            STILL_BROKEN_BEFORE="$t" ;;
    GOOD)   printf '  %-20s ✓ 已修复\n' "$t"
            if [ -z "$FIX_VERSION" ]; then FIX_VERSION="$t"; fi ;;
    UNKNOWN) printf '  %-20s ? 无法判断（%s）\n' "$t" "$CHECK_REASON"
            UNKNOWN_SEEN="$UNKNOWN_SEEN $t" ;;
  esac
  # BAD → GOOD 的转变点一旦出现，后续版本不必再判 —— 但**不能**因此跳过
  # UNKNOWN（UNKNOWN 不能被当成 GOOD）。这里只在找到 GOOD 后停止。
  [ -n "$FIX_VERSION" ] && break
done

printf '\nVERSION_TABLE=\n'
while IFS=$'\t' read -r t st _rs; do
  [ -n "$t" ] || continue
  printf '%s=%s,' "$t" "$st"
done < "$CACHE"
printf '\n'

if [ -n "$UNKNOWN_SEEN" ]; then
  warn "以下版本无法判断（UNKNOWN）：$UNKNOWN_SEEN"
  warn "UNKNOWN **不等于** 已修复 —— 判据命令返回了非预期退出码，通常意味着"
  warn "构建环境异常（缺编译器 / 缺依赖 / 测试跑不起来），而不是 bug 被修好了。"
  warn "请修好判据命令或补齐环境后重跑。"
fi

if [ -n "$FIX_VERSION" ]; then
  printf 'FIX_VERSION=%s\n' "$FIX_VERSION"
  [ -n "$STILL_BROKEN_BEFORE" ] && printf 'STILL_BROKEN_BEFORE=%s\n' "$STILL_BROKEN_BEFORE"
  printf 'CHECKED=%s\n' "$CHECKED"
  cat <<EOS

解读：这个 bug 在 **$FIX_VERSION** 被修好；**$STILL_BROKEN_BEFORE** 仍有问题。
下一步：用 collect.sh 在 [$STILL_BROKEN_BEFORE .. $FIX_VERSION] 这个**更窄的区间**上取证，
      锁定具体是哪次提交做的修改。
      bash collect.sh <repo> $STILL_BROKEN_BEFORE $FIX_VERSION --path <file> --range <s>,<e> ...
EOS
else
  printf 'FIX_VERSION=\n'
  printf 'CHECKED=%s\n' "$CHECKED"

  # --- 最新代码上还有没有这个问题？ -------------------------------------------
  # 关键：HEAD 上可能没有 tag，所以上面的版本序列判完了，也不能据此推断
  # "最新代码上问题仍然存在"。必须**单独**对 GOOD_SHA 判一次。
  check_version "$GOOD_SHA"
  HEAD_STATUS="$CHECK_STATUS"
  HEAD_REASON="$CHECK_REASON"
  case "$HEAD_STATUS" in
    BAD)
      printf 'LATEST_STATUS=BAD\n'
      printf 'LATEST_COMMIT=%s\n' "$GOOD_SHA"
      ;;
    GOOD)
      printf 'LATEST_STATUS=GOOD\n'
      printf 'LATEST_COMMIT=%s\n' "$GOOD_SHA"
      ;;
    *)
      printf 'LATEST_STATUS=UNKNOWN\n'
      printf 'LATEST_COMMIT=%s\n' "$GOOD_SHA"
      ;;
  esac

  if [ "$HEAD_STATUS" = "BAD" ]; then
    cat <<EOS

结论：**最新代码上这个问题仍然存在**（${GOOD_SHA}）。
      判据结果：$HEAD_REASON
      因此无法给出"修复版本"—— 它还没有被修好。
EOS
    # 交给统一的报告生成器：开源项目给社区报告草稿，私有项目给修改建议。
    # 报告需要报错原文、涉及路径、判据、复现步骤 —— 这些通过环境变量传入。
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

  warn "在给出的版本区间内没找到"bug 消失"的转变点。可能原因："
  warn "  1) 判据不对（文本/符号选错了）—— 换判据重试"
  warn "  2) 修复发生在好版本之后的某个提交（但尚未发版）"
  warn "  3) 修复在好版本里，但不在 --path 指定的文件里 —— 去掉 --path 用 --all-versions 重查"
  [ -n "$UNKNOWN_SEEN" ] && warn "  4) 有版本处于 UNKNOWN 状态 —— 不能排除修复其实已发生"
  [ "$HEAD_STATUS" = "BAD" ] && warn "  5) 已确认：最新代码上问题仍然存在（见上面的结论与建议）"
fi
