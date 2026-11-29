#!/usr/bin/env bash
# verify.sh —— 阶段 4：对强候选做确定性验证（方法 A 二分 / B 父提交对比 / C 反向验证）。
#
# 用法：
#   verify.sh <repo> <candidate> --A <问题版本> --B <修复版本>
#             [--path P]... [--sym S]... [--symfile FILE] [--range S,E]
#             [--fixed FILE] [--run-cmd 'CMD'] [--no-run] [--keep] [--context N]
#             [--timeout SEC]
#
# 安全：所有需要改工作树的操作（bisect / revert）都在**临时 worktree** 中执行，
#       绝不触碰用户仓库的工作区与索引（--keep 保留临时 worktree 供人工排查）。
#
# --run-cmd 的判据约定（决定结论强度）—— 方向不能反：
#       判据测试「报错触发条件是否仍成立」，采用**三态**返回码：
#         0   = BAD   缺陷仍然存在
#         1   = GOOD  缺陷已经消失
#         125 = UNKNOWN 当前环境/命令异常，无法判断
#         其它非 0 退出码 = UNKNOWN（**不能**当成 GOOD）
#
#       ⚠ --run-cmd 会**执行用户提供的 shell 命令**。命令返回非 0 往往只是
#         "编译器没装 / 依赖缺失 / 构建环境坏了"，而不是"bug 被修好了"。
#         所以只有明确的 1 才算 GOOD，其余一律 UNKNOWN（跳过，不下结论）。
#
#       git bisect 的原生约定是 0=good / 1-127=bad / 125=skip。
#       我们的三态与它**恰好同向**：缺陷仍在(0) → git good；缺陷已消失(1) → git bad。
#       但 `bisect start` 的参数要按 git 语义摆对：**修复版本**在 git 眼里是
#       "bad"（缺陷已消失）的一端，"问题版本"是 "good" 的一端 —— 这样
#       "first bad commit" 才真的等于"首个让缺陷消失的提交"。
#       唯一需要翻译的是 UNKNOWN：判据返回 125 或任何非 0/1 的退出码时，
#       必须让 git **跳过**该提交，否则"编译器没装"会被误判成"这个提交修好了"。
#
#       例（条件仍在 → 0）：
#         grep -q "error: .FOO_H. undeclared" <(make foo.o 2>&1)   # 编译错误还在
#         grep -q "strcpy(dst, src)" src/foo.c                     # 危险调用还在
#       反例（方向反了，会得到无意义结果）：
#         grep -q "define FOO_H" include/foo.h                     # 这测的是"修复特征存在"
#       若确实只有"修复特征"可测，用 ! 反转：! grep -q "define FOO_H" include/foo.h
#
# --keep：保留验证用的临时 worktree 供人工排查（**真的保留**，不会删掉）。
#         保留时输出完整路径与可复制的清理命令。
#
# --timeout SEC：判据命令的截止时间（默认 300 秒）。判据卡住（等网络/
#         等 stdin/跑不完的测试/起了守护进程）时，超时后杀掉整棵进程树，
#         该提交按"无法判断"跳过 —— **不会**被当成"缺陷已消失"。
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$HERE/lib.sh"

REPO=""; CAND=""; AA=""; BB=""
PATHS=(); SYMS=(); SYMFILE=""; RANGE=""; FIXED=""
RUNCMD=""; NO_RUN=0; KEEP=0; CTX=3
# 判据命令的截止时间（秒）。默认取 lib.sh 的默认值，可用 --timeout 覆盖。
CRIT_TIMEOUT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --A)           AA="${2:-}"; shift 2 ;;
    --A=*)         AA="${1#*=}"; shift ;;
    --B)           BB="${2:-}"; shift 2 ;;
    --B=*)         BB="${1#*=}"; shift ;;
    --path)        PATHS+=("${2:-}"); shift 2 ;;
    --path=*)      PATHS+=("${1#*=}"); shift ;;
    --sym)         SYMS+=("${2:-}"); shift 2 ;;
    --sym=*)       SYMS+=("${1#*=}"); shift ;;
    --symfile)     SYMFILE="${2:-}"; shift 2 ;;
    --symfile=*)   SYMFILE="${1#*=}"; shift ;;
    --range)       RANGE="${2:-}"; shift 2 ;;
    --range=*)     RANGE="${1#*=}"; shift ;;
    --fixed)       FIXED="${2:-}"; shift 2 ;;
    --fixed=*)     FIXED="${1#*=}"; shift ;;
    --run-cmd)     RUNCMD="${2:-}"; shift 2 ;;
    --run-cmd=*)   RUNCMD="${1#*=}"; shift ;;
    --timeout)     CRIT_TIMEOUT="${2:-}"; shift 2 ;;
    --timeout=*)   CRIT_TIMEOUT="${1#*=}"; shift ;;
    --no-run)      NO_RUN=1; shift ;;
    --keep)        KEEP=1; shift ;;
    --context)     CTX="${2:-3}"; shift 2 ;;
    --context=*)   CTX="${1#*=}"; shift ;;
    -h|--help)     sed -n '2,22p' "$0"; exit 0 ;;
    -*)            die "未知参数: $1" ;;
    *)             if [ -z "$REPO" ]; then REPO="$1"; elif [ -z "$CAND" ]; then CAND="$1"; else die "多余参数: $1"; fi; shift ;;
  esac
done
[ -n "$REPO" ] && [ -n "$CAND" ] || die "用法: verify.sh <repo> <candidate> --A A --B B [选项]"
require_git_repo "$REPO"
REPO=$(cd "$REPO" && pwd)
CAND=$(resolve_ref "$REPO" "$CAND") || die "候选 commit 无法解析: $CAND"
CAND_P=$(git -C "$REPO" rev-parse --verify --quiet "${CAND}^" 2>/dev/null || true)
[ -n "$CAND_P" ] || die "候选 commit 没有父提交（根提交），无法做父提交对比"

# 判据命令的截止时间。写错（非法/非正数）时**明确报错**而不是悄悄用默认值。
if [ -n "$CRIT_TIMEOUT" ]; then
  case "$CRIT_TIMEOUT" in
    ''|*[!0-9]*) die "--timeout 必须是正整数秒数: '$CRIT_TIMEOUT'" ;;
  esac
  [ "$CRIT_TIMEOUT" -gt 0 ] || die "--timeout 必须大于 0: '$CRIT_TIMEOUT'"
fi
CRIT_TIMEOUT=$(criterion_timeout "$CRIT_TIMEOUT")

RES_A="n/a"; RES_B="n/a"; RES_C="n/a"
if [ "${#PATHS[@]}" -gt 0 ]; then
  for i in "${!PATHS[@]}"; do PATHS[$i]=$(rel_path "$REPO" "${PATHS[$i]}"); done
fi
if [ -n "$SYMFILE" ] && [ -f "$SYMFILE" ]; then
  while IFS= read -r l; do [ -n "$l" ] && SYMS+=("$l"); done \
    < <(tr -d '\r' < "$SYMFILE" | awk -F'\t' 'NF>2{print $3; next} {print $1}' | awk '!seen[$0]++')
fi
if [ -n "$AA" ]; then AA=$(resolve_ref "$REPO" "$AA") || die "--A 无法解析"; fi
if [ -n "$BB" ]; then BB=$(resolve_ref "$REPO" "$BB") || die "--B 无法解析"; fi

show_path() { git -C "$REPO" cat-file -p "$1:$2" 2>/dev/null || true; }
occ() {
  [ -n "$1" ] || { printf '0'; return 0; }
  printf '%s' "$1" | grep -oF -- "$2" 2>/dev/null | wc -l | tr -d ' '
  return 0
}
SHOW_SCOPE=(-m --first-parent)
[ "$(git -C "$REPO" rev-list --no-walk --count --merges "$CAND" 2>/dev/null || echo 0)" = "1" ] \
  && SCOPENOTE="（merge 提交，按 first-parent 展开）" || SCOPENOTE=""

echo "################################################################"
printf '候选       %s  %s\n' "$(short_sha "$REPO" "$CAND")" "$(subject_of "$REPO" "$CAND")"
printf '父提交     %s\n' "$(short_sha "$REPO" "$CAND_P")"
[ -n "$AA" ] && printf '问题版本   %s（用户给的问题版本锚点）\n' "$(short_sha "$REPO" "$AA")"
[ -n "$BB" ] && printf '好版本     %s（用户给的好版本锚点）\n' "$(short_sha "$REPO" "$BB")"
printf '路径       %s\n' "${PATHS[*]:-<未限定，符号对比将跳过>}"

# 版本归属（"这个 bug 在哪个版本修好的"）
version_attribution "$REPO" "$CAND"
printf '修复版本   %s（首次包含该修复提交的发布版本）\n' "${FIRST_CONTAINING_TAG:-<尚未进入任何发布 tag>}"
[ -n "$PREVIOUS_TAG" ] && printf '上个版本   %s（仍含此缺陷）\n' "$PREVIOUS_TAG"
if [ "$AMBIGUOUS_LINES" = "yes" ]; then
  printf '⚠ 多条发布线包含该修复，各线归属：\n'
  printf '%s' "$RELEASE_LINES" | sed 's/^/  /'
  printf '  包含该修复的分支: %s\n' "$BRANCHES_CONTAINING"
fi
echo "################################################################"

# ---------------------------------------------------------------- 方法 B
echo
echo "=== 方法 B：父提交对比 ${SCOPENOTE}==="
printf -- '--- git show -U%s <cand> ---\n' "$CTX"
git -C "$REPO" show "${SHOW_SCOPE[@]}" --format='' -U"$CTX" "$CAND" ${PATHS[@]+-- "${PATHS[@]}"} 2>/dev/null | head -n 160 || true

echo
printf -- '--- 报错相关符号：父提交 vs 候选提交 ---\n'
if [ "${#SYMS[@]}" -gt 0 ] && [ "${#PATHS[@]}" -gt 0 ]; then
  DISAPPEARED=0; APPEARED=0; SAME=0
  for p in "${PATHS[@]}"; do
    PTXT=$(show_path "$CAND_P" "$p"); CTXT=$(show_path "$CAND" "$p")
    printf -- '-- %s\n   %-46s %8s %8s %s\n' "$p" "符号" "父提交" "候选提交" "判定"
    for s in "${SYMS[@]}"; do
      a=$(occ "$PTXT" "$s"); b=$(occ "$CTXT" "$s")
      if [ "$a" -gt 0 ] && [ "$b" -eq 0 ]; then verdict="父有/候选无 → 触发条件被消除"; DISAPPEARED=$((DISAPPEARED+1))
      elif [ "$a" -eq 0 ] && [ "$b" -gt 0 ]; then verdict="父无/候选有 → 补上了缺失的东西"; APPEARED=$((APPEARED+1))
      elif [ "$a" != "$b" ]; then verdict="数量变化 ${a}→$b"
      else verdict="数量不变（此符号不是改动点）"; SAME=$((SAME+1)); fi
      printf '   %-46s %8s %8s %s\n' "$s" "$a" "$b" "$verdict"
    done
  done
  printf '\n符号层面: 被消除 %s 个 / 被补上 %s 个 / 无变化 %s 个\n' "$DISAPPEARED" "$APPEARED" "$SAME"
  if [ "$DISAPPEARED" -gt 0 ] || [ "$APPEARED" -gt 0 ]; then
    RES_B="pass(符号层面)"
    printf '判定: 该 commit 在符号层面改变了报错相关代码 → 方法 B 通过\n'
  else
    RES_B="inconclusive"
    printf '判定: 符号出现次数未变 —— 改动可能在条件判断/顺序/类型层面。\n'
    printf '      需要人工看上面的 diff：若 diff 修改的正是报错逻辑行，方法 B 仍算通过；否则视为不确定。\n'
  fi
else
  printf '（缺少 --sym 与 --path，无法自动判定；请人工核对上面 diff 是否改变报错相关逻辑）\n'
fi

# 报错行范围对比（--range 真正生效）：
# 父提交与候选提交中，报错区的内容是否发生了变化？变了 = 候选动了报错现场。
if [ -n "$RANGE" ] && [ "${#PATHS[@]}" -gt 0 ]; then
  echo
  printf -- '--- 报错行范围 %s 的内容对比（父提交 vs 候选提交）---\n' "$RANGE"
  rs=${RANGE%%,*}; re=${RANGE##*,}
  for p in "${PATHS[@]}"; do
    PSUB=$(show_path "$CAND_P" "$p" | sed -n "${rs},${re}p")
    CSUB=$(show_path "$CAND" "$p" | sed -n "${rs},${re}p")
    printf -- '-- %s (行 %s-%s)\n' "$p" "$rs" "$re"
    if [ "$PSUB" = "$CSUB" ]; then
      printf '   父提交与候选提交在该行范围内内容完全相同 → 该 commit 未触及报错现场\n'
      printf '   父:\n%s\n' "$PSUB" | sed 's/^/     /'
      if [ "$RES_B" = "n/a" ]; then RES_B="inconclusive(报错区内容未变)"; fi
    else
      printf '   内容发生变化 → 该 commit 触及了报错现场：\n'
      printf '%s\n' "$PSUB"  | sed 's/^/     - /'
      printf '%s\n' "$CSUB"  | sed 's/^/     + /'
      if [ "$RES_B" = "n/a" ] || [ "$RES_B" = "inconclusive" ]; then
        RES_B="pass(报错行范围内容在候选提交中发生改变)"
      fi
    fi
  done
  printf '   判定: %s\n' "$RES_B"
fi

# 已修复代码行落点（B 的最强形态）
if [ -n "$FIXED" ] && [ -f "$FIXED" ] && [ "${#PATHS[@]}" -gt 0 ]; then
  # **遍历全部路径**，不是只看第一个。旧实现只取 ${PATHS[0]}，
  # 修复落在第二个文件里时这一节会整段为空 —— 而这是判定"强候选"
  # 最直接的证据，丢掉它等于把强候选降成弱候选。
  #
  # 统计按**全部路径累计**：修复代码行要"在任一候选路径里出现、且在所有父路径里都不出现"
  # 才算落点成立。跨文件的修复（一半在 a.c、一半在 b.c）必须能合并判定。
  YES_C=0; NO_P=0; N=0
  echo
  printf -- '--- 「已修复代码」行落点（理想：候选 YES / 父 NO）---\n'
  while IFS= read -r l; do
    l=$(printf '%s' "$l" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    [ "${#l}" -ge 8 ] || continue
    printf '%s' "$l" | grep -qE '^[[:punct:][:space:]]+$' && continue
    # 在**任一**候选路径里出现即可
    inC="no"; inP="no"; where=""
    for p in "${PATHS[@]}"; do
      PTXT=$(show_path "$CAND_P" "$p"); CTXT=$(show_path "$CAND" "$p")
      if [ "$inC" != "YES" ] && [ -n "$CTXT" ] && printf '%s' "$CTXT" | grep -qF -- "$l"; then
        inC="YES"; where="$p"
      fi
      if [ -n "$PTXT" ] && printf '%s' "$PTXT" | grep -qF -- "$l"; then inP="YES"; fi
    done
    printf '   [候选:%s 父:%s] %s%s\n' "$inC" "$inP" "$l" "${where:+  ($where)}"
    [ "$inC" = "YES" ] && YES_C=$((YES_C+1))
    [ "$inP" = "no" ] && NO_P=$((NO_P+1))
    N=$((N+1)); [ "$N" -ge 15 ] && break
  done < <(tr -d '\r' < "$FIXED" | awk '!seen[$0]++')
  printf '   统计: 检查 %s 行，候选提交命中 %s 行，父提交未命中 %s 行\n' "$N" "$YES_C" "$NO_P"
  if [ "$N" -gt 0 ] && [ "$YES_C" -eq "$N" ] && [ "$NO_P" -eq "$N" ]; then
    RES_B="pass(修复代码行 100% 落点)"
    printf '判定: 修复版代码全部由该 commit 引入、且父提交中都不存在 → 方法 B 强通过\n'
  fi
fi

# ---------------------------------------------------------------- 方法 A
echo
echo "=== 方法 A：二分验证 ==="
if [ -n "$AA" ] && [ -n "$BB" ]; then
  printf -- '--- A1 静态：候选之前（%s..%s^）同一路径的改动 ---\n' "$(short_sha "$REPO" "$AA")" "$(short_sha "$REPO" "$CAND")"
  git -C "$REPO" log --format='%h %s' "$AA..$CAND_P" ${PATHS[@]+-- "${PATHS[@]}"} 2>/dev/null | head -n 30 || true
  printf -- '--- A2 静态：候选之后到修复版本（%s^..%s）同一路径的改动 ---\n' "$(short_sha "$REPO" "$CAND")" "$(short_sha "$REPO" "$BB")"
  git -C "$REPO" log --format='%h %s' "$CAND^..$BB" ${PATHS[@]+-- "${PATHS[@]}"} 2>/dev/null | head -n 30 || true
  printf '解读：A1 若为空或与报错无关 → 候选就是该路径上首个修复；\n'
  printf '      A2 非空 → 检查其后是否又把该修复改回去（若有，需把后续 commit 一并纳入解释）。\n'
  RES_A="static-only"
fi

# --- 临时 worktree 生命周期管理 ------------------------------------------------
#
# 关键约束：
#   1. --keep 必须**先判断再删除**。旧实现先 `worktree remove` 再看 KEEP，
#      结果打印"已保留"但目录其实已经没了 —— 用户照着提示去调试会扑空。
#   2. 方法 A 与方法 C 的 worktree 生命周期必须统一管理，
#      不能各写一套 trap（多个 trap 会互相覆盖，导致 worktree 泄漏）。
#   3. 正常退出、异常退出、Ctrl+C(SIGINT)、SIGTERM 都要能清理。
#
# 实现：用一个全局的 EXIT trap 统一清理；--keep 时**跳过删除**并打印
#       完整、可复制的路径与清理命令。
WT_LIST=""        # 需要清理的 worktree 路径（空格分隔）
WT_TMPDIRS=""     # 需要删除的临时父目录

wt_register() {  # $1 = worktree 路径；$2 = 临时父目录
  WT_LIST="$WT_LIST $1"
  [ -n "${2:-}" ] && WT_TMPDIRS="$WT_TMPDIRS $2"
  return 0
}

wt_cleanup() {
  local rc=$?
  local w d
  if [ "$KEEP" = "1" ]; then
    # 保留模式：**不删** worktree。只在确有保留项时打印提示。
    if [ -n "$(printf '%s' "$WT_LIST" | tr -d ' ')" ]; then
      printf 'KEEP: 临时 worktree 已保留（未删除）：\n'
      for w in $WT_LIST; do
        [ -n "$w" ] || continue
        printf '  路径: %s\n' "$w"
        printf '    查看: git -C "%s" worktree list\n' "$REPO"
        printf '    清理: git -C "%s" worktree remove --force "%s"\n' "$REPO" "$w"
        printf '    或彻底删除（含残留目录）: rm -rf "%s"\n' "$w"
      done
    fi
  else
    for w in $WT_LIST; do
      [ -n "$w" ] || continue
      git -C "$REPO" worktree remove --force "$w" >/dev/null 2>&1 || true
    done
    for d in $WT_TMPDIRS; do
      [ -n "$d" ] || continue
      rm -rf "$d" 2>/dev/null || true
    done
  fi
  # --keep 时临时父目录里除 worktree 外还有脚本/日志，保留它们供排查
  return $rc
}

# 无论是否提供 --run-cmd，方法 C 也会建 worktree —— 所以 trap 必须**总是**装上，
# 否则方法 C 的 worktree 会泄漏。
trap wt_cleanup EXIT
trap 'wt_cleanup; exit 130' INT TERM

if [ -n "$RUNCMD" ] && [ "$NO_RUN" = "0" ]; then
  if [ -z "$AA" ] || [ -z "$BB" ]; then
    warn "--run-cmd 需要同时给 --A 与 --B，跳过真实 bisect"
    RES_A="n/a(缺 --A/--B)"
  else
    TMP=$(mktmpdir)
    WT="$TMP/wt"
    printf -- '--- A3 真实 bisect（临时 worktree: %s）---\n' "$WT"
    note "git worktree add --detach '$WT' '$(short_sha "$REPO" "$BB")'"
    if ! git -C "$REPO" worktree add --detach "$WT" "$BB" >/dev/null 2>&1; then
      warn "worktree add 失败（blobless clone 可能需要联网取 blob；或路径被占用）"
      RES_A="fail(worktree 无法创建)"
    else
      wt_register "$WT" "$TMP"
      BOUT="$TMP/bisect.out"
      # 判据写成脚本文件再执行，而不是 `bisect run bash -c "<cmd>"`：
      # git bisect run 内部会用 /bin/sh -c 拼接整条命令，嵌套引号在不同
      # 平台的 sh（Linux 的 dash vs macOS 的 bash 3.2 POSIX mode）里解析规则不同，
      # 判据里的双引号会被吃掉。走脚本文件就没有这一层引号嵌套。
      #
      # 判据脚本内部按**三态约定**返回：
      #   0 = BAD(缺陷仍在) 1 = GOOD(缺陷已消失) 125 = UNKNOWN(跳过)
      #
      # git bisect run 的原生约定是 0=good / 1-127=bad / 125=skip。
      # 我们的约定与它**恰好同向**：缺陷仍在(0) → git good；缺陷已消失(1) → git bad。
      # 前提是 `bisect start` 的参数要按 git 的语义摆对（见下）。
      #
      # 唯一需要翻译的是 UNKNOWN：判据返回 125 或任何非 0/1 的退出码时，
      # 必须让 git **跳过**这个提交（exit 125），而不是当成 "bad"（缺陷已消失）。
      # 否则"编译器没装"这类构建失败会被误判成"这个提交修好了 bug"。
      CRIT="$TMP/criterion.sh"
      # 用户命令写进**独立文件**，不内嵌进引号字符串 ——
      # 内嵌时的引号转义很容易出错（命令里有单引号、反引号、$ 等都会踩坑）。
      # 写文件后由 `bash <file>` 执行，语义与用户直接敲这条命令一致。
      USERCMD="$TMP/user_criterion.sh"
      {
        printf '#!/usr/bin/env bash\n'
        printf 'cd "%s" || exit 125\n' "$WT"
        printf '%s\n' "$RUNCMD"
      } > "$USERCMD"
      chmod +x "$USERCMD" 2>/dev/null || true
      {
        printf '#!/usr/bin/env bash\n'
        printf '# --- 带截止时间执行判据（防卡死）---\n'
        printf '# git bisect run 会**逐个提交**调用本脚本。判据若卡住\n'
        printf '# （等网络/等 stdin/跑不完的测试/起了守护进程），\n'
        printf '# 整个 bisect 就会挂死 —— 所以必须有截止时间。\n'
        printf '#\n'
        printf '# 超时后杀掉**整棵进程树**：只杀顶层进程会留下孤儿继续跑\n'
        printf '# （make → cc → ld 这种嵌套很常见）。\n'
        printf '#\n'
        printf '# 超时 → 125 → git **跳过**该提交（与"无法判断"同类）。\n'
        printf '# 绝不能当成 "bad"（缺陷已消失）—— 那会得出一个基于\n'
        printf '# 超时假象的修复结论，比没有结论更糟。\n'
        printf 'LIMIT=%s\n' "$CRIT_TIMEOUT"
        printf 'OUT=$(mktemp)\n'
        printf 'if command -v timeout >/dev/null 2>&1; then\n'
        printf '  timeout -k 5 "$LIMIT" bash "%s" >"$OUT" 2>&1 </dev/null\n' "$USERCMD"
        printf '  rc=$?\n'
        printf 'else\n'
        printf '  # 纯 bash 回退（macOS 没有 coreutils timeout）：\n'
        printf '  # set -m 让后台作业成为独立进程组的组长，\n'
        printf '  # 于是 `kill -- -PID` 能整组杀掉。\n'
        printf '  set -m\n'
        printf '  ( exec bash "%s" ) >"$OUT" 2>&1 </dev/null &\n' "$USERCMD"
        printf '  pid=$!\n'
        printf '  set +m\n'
        printf '  rc=125; elapsed=0\n'
        printf '  while kill -0 "$pid" 2>/dev/null; do\n'
        printf '    if [ "$elapsed" -ge "$LIMIT" ]; then\n'
        printf '      kill -TERM -- "-$pid" 2>/dev/null || true\n'
        printf '      sleep 1\n'
        printf '      kill -KILL -- "-$pid" 2>/dev/null || true\n'
        printf '      kill -KILL "$pid" 2>/dev/null || true\n'
        printf '      rc=124\n'
        printf '      break\n'
        printf '    fi\n'
        printf '    sleep 1; elapsed=$((elapsed+1))\n'
        printf '  done\n'
        printf '  wait "$pid" 2>/dev/null || true\n'
        printf 'fi\n'
        printf 'cat "$OUT"; rm -f "$OUT"\n'
        printf 'if [ "$rc" = "124" ]; then\n'
        printf '  echo "判据超时（超过 ${LIMIT} 秒）—— 跳过该提交" >&2\n'
        printf '  exit 125\n'
        printf 'fi\n'
        printf '# --- 三态翻译（由 verify.sh 自动追加）---\n'
        printf 'case "$rc" in\n'
        printf '  0)   exit 0   ;;\n'   # 缺陷仍在   → git good
        printf '  1)   exit 1   ;;\n'   # 缺陷已消失 → git bad
        printf '  125) exit 125 ;;\n'   # 显式跳过
        printf '  *)   echo "判据返回 ${rc}（非 0/1/125）—— 视为无法判断（跳过该提交）" >&2\n'
        printf '       exit 125 ;;\n'
        printf 'esac\n'
      } > "$CRIT"
      chmod +x "$CRIT" 2>/dev/null || true
      set +e
      {
        # git bisect start <bad> <good>：第一个参数是"坏"的一端。
        # 我们要找的是"首个让缺陷**消失**的提交"，所以在 git 的语义里
        # 缺陷已消失的一端（BB，修复版本）才是 "bad"，缺陷仍在的一端
        # （AA，问题版本）是 "good"。这样 git 找到的 first 'bad' commit
        # 才是我们要的"首个修复提交"。
        git -C "$WT" bisect start "$BB" "$AA"
        git -C "$WT" bisect run "$CRIT"
      } > "$BOUT" 2>&1
      BRC=$?
      # git 2.4x+ 输出带引号：is the first 'bad' commit；老版本无引号
      FBC=$(grep -m1 -E "is the first '?bad'? commit" "$BOUT" | grep -oE '[0-9a-f]{7,40}' | head -1 || true)
      set -e
      tail -n 25 "$BOUT" || true

      # ⚠ 重要：git 在**所有提交都被跳过**时，输出的是
      #     "The first 'bad' commit could be any of:" + 候选列表
      # 它的措辞里同样含有 "first 'bad' commit" —— 会被上面的正则误匹配，
      # 于是把"一个提交都没测成"当成"成功定位到 first bad commit"。
      #
      # 这在判据超时时必然发生（全部跳过）—— 结论会变成"方法 A 通过"，
      # 而实际上**什么都没验证**。那是一个基于超时假象的假结论，
      # 比没有结论糟糕得多。所以这里必须先识别这种情况。
      SKIPPED_ALL=0
      if grep -qE "only 'skip'ped commits left|could be any of|cannot bisect more" "$BOUT"; then
        SKIPPED_ALL=1
        FBC=""
      fi

      if [ "$SKIPPED_ALL" = "1" ]; then
        RES_A="inconclusive(所有提交都被跳过，未验证任何提交)"
        printf '判定: **所有提交都被跳过**（判据未能对任何提交给出结论）—— 无法验证。\n'
        printf '      常见原因：判据命令超时（--timeout %s 秒太短）、判据返回了 125 或其它非预期退出码、\n' "$CRIT_TIMEOUT"
        printf '      或构建环境异常（缺编译器/缺依赖）。\n'
        printf '      这**不是**"验证通过" —— 请调大 --timeout 或修好判据命令后重跑。\n'
      elif [ -n "$FBC" ]; then
        printf 'first bad commit = %s  (%s)\n' "$FBC" "$(subject_of "$REPO" "$FBC")"
        if [ "$(resolve_ref "$REPO" "$FBC")" = "$CAND" ]; then
          RES_A="pass(首个使报错消失的提交)"
          printf '判定: 该 commit 正是使报错消失的第一个提交 → 方法 A 通过\n'
        else
          RES_A="fail(首个 bad commit 是别的提交)"
          printf '判定: 首个 bad commit 是 %s，与候选不一致 → 需要检查候选是否只是等价/前置改动\n' "$(short_sha "$REPO" "$FBC")"
        fi
      else
        RES_A="inconclusive(bisect 未给出 first bad commit, rc=$BRC)"
        printf '判定: 未能从 bisect 输出中解析出 first bad commit（rc=%s）。\n' "$BRC"
        printf '      检查 --run-cmd 的退出码：0=缺陷仍在 1=缺陷已消失 125=跳过（其它退出码一律按跳过处理）。\n'
      fi
      git -C "$WT" bisect reset >/dev/null 2>&1 || true
    fi
  fi
else
  printf '（未提供 --run-cmd，跳过真实 bisect；见 references/verification.md 了解如何写判据命令）\n'
fi

# ---------------------------------------------------------------- 方法 C
echo
echo "=== 方法 C：反向验证（在临时 worktree 上 revert 候选）==="
if [ -z "$BB" ]; then
  printf '（需要 --B 才能建立反向验证基线，跳过）\n'
  RES_C="n/a(缺 --B)"
else
  CAND_IS_ANCESTOR=1
  git -C "$REPO" merge-base --is-ancestor "$CAND" "$BB" 2>/dev/null || CAND_IS_ANCESTOR=0
  if [ "$CAND_IS_ANCESTOR" = "0" ]; then
    printf '（候选 %s 不是修复版本 %s 的祖先，无法在其上 revert；改用 cherry-pick -n 到修复版本？\n' \
      "$(short_sha "$REPO" "$CAND")" "$(short_sha "$REPO" "$BB")"
    printf '  这里退化为静态推演：见方法 B 的父提交对比）\n'
    RES_C="n/a(候选非修复版本祖先)"
  else
    TMP2=$(mktmpdir)
    WT2="$TMP2/wt"
    if ! git -C "$REPO" worktree add --detach "$WT2" "$BB" >/dev/null 2>&1; then
      warn "worktree add 失败，跳过方法 C"
      RES_C="fail(worktree 无法创建)"
      rm -rf "$TMP2" 2>/dev/null || true
    else
      # 与方法 A 共用同一套生命周期管理（同一个 EXIT trap）
      wt_register "$WT2" "$TMP2"
      set +e
      git -C "$WT2" revert --no-commit "$CAND" > "$TMP2/revert.out" 2>&1
      RRC=$?
      set -e
      if [ "$RRC" -ne 0 ]; then
        printf 'revert 未能干净应用（rc=%s）：\n' "$RRC"
        head -n 15 "$TMP2/revert.out" || true
        printf '解读：不能干净回滚 ≠ 候选不是修复；这通常只是后续提交在同一区域继续改过。\n'
        printf '      此时以「方法 B + git show 候选^:file 对比」为准，并在结论里注明反向验证未通过。\n'
        RES_C="inconclusive(revert 未干净应用)"
      else
        printf 'revert 已干净应用（--no-commit）。\n'
        if [ "${#PATHS[@]}" -gt 0 ] && [ "${#SYMS[@]}" -gt 0 ]; then
          printf -- '--- 回滚后 报错相关符号 状态（对比修复版本 / 父提交）---\n'
          RESTORED=0; TOTAL=0
          for p in "${PATHS[@]}"; do
            WTXT=$(cat "$WT2/$p" 2>/dev/null || true)
            BTXT=$(show_path "$BB" "$p"); PTXT=$(show_path "$CAND_P" "$p")
            printf -- '-- %s\n   %-44s %10s %10s %10s\n' "$p" "符号" "修复版本" "回滚后" "父提交"
            for s in "${SYMS[@]}"; do
              b=$(occ "$BTXT" "$s"); r=$(occ "$WTXT" "$s"); a=$(occ "$PTXT" "$s")
              printf '   %-44s %10s %10s %10s\n' "$s" "$b" "$r" "$a"
              TOTAL=$((TOTAL+1))
              [ "$r" = "$a" ] && RESTORED=$((RESTORED+1))
            done
          done
          printf '\n符号状态回到父提交水平的比例: %s/%s\n' "$RESTORED" "$TOTAL"
          if [ "$RESTORED" = "$TOTAL" ] && [ "$TOTAL" -gt 0 ]; then
            RES_C="pass(回滚后报错形态重建)"
            printf '判定: 回滚该 commit 后，报错相关符号状态完全回到父提交 → 该 commit 是消除该形态的直接原因\n'
          else
            RES_C="inconclusive(回滚后形态与父提交不完全一致)"
          fi
        fi
        if [ -n "$RUNCMD" ] && [ "$NO_RUN" = "0" ]; then
          printf -- '--- 回滚后运行判据命令（三态约定：0=缺陷仍在 1=缺陷已消失 125=跳过）---\n'
          set +e
          # dr_run_criterion 的返回值恒为 0 —— 真实退出码在 DR_CRIT_RAW_RC 里。
          dr_run_criterion "$WT2" "$RUNCMD" "$CRIT_TIMEOUT" > "$TMP2/run.out" 2>&1
          RRC2="$DR_CRIT_RAW_RC"
          set -e
          tail -n 15 "$TMP2/run.out" || true
          printf '退出码 = %s\n' "$RRC2"
          # 超时 → 无法判断（不是"触发条件没重建"）
          if [ "$DR_CRIT_TIMED_OUT" = "yes" ]; then
            RES_C="inconclusive(revert 后判据超时，无法判断)"
            printf '判定: 回滚后判据命令超时（超过 %s 秒）—— 无法判断触发条件是否重建\n' "$CRIT_TIMEOUT"
            printf '      超时不是"缺陷已消失"，也不是"触发条件没重建" —— 一律按无法判断处理。\n'
          else
          case "$RRC2" in
            0)
              RES_C="pass(revert 后触发条件重建(判据=0)，与 bisect 约定一致)"
              printf '判定: 回滚后判据命令重新满足（触发条件回到父提交状态）→ 原 commit 是消除该形态的直接原因\n'
              ;;
            1)
              RES_C="fail(revert 后触发条件未重建)"
              printf '判定: 回滚后判据命令仍不满足 → 触发条件没有随 revert 恢复，该 commit 可能只是修复的一部分\n'
              ;;
            125)
              RES_C="inconclusive(revert 后判据返回 125，无法判断)"
              printf '判定: 回滚后判据命令返回 125（显式跳过）→ 无法判断触发条件是否重建\n'
              ;;
            *)
              RES_C="inconclusive(revert 后判据返回 ${RRC2}，非预期退出码)"
              printf '判定: 回滚后判据命令返回 %s（非 0/1/125）—— 视为无法判断，不能当成"触发条件未重建"\n' "$RRC2"
              printf '      非预期退出码通常意味着构建环境异常（缺编译器/缺依赖）。\n'
              ;;
          esac
          fi
        fi
      fi
      # 清理未提交的 revert（worktree 即将被删除，重置只是保险）
      # 注意：真正的删除统一由 wt_cleanup（EXIT trap）负责 ——
      # 这里只把工作树恢复干净，这样 --keep 保留的 worktree 也不会带着脏状态。
      git -C "$WT2" reset --hard >/dev/null 2>&1 || true
    fi
  fi
fi

echo
printf 'VERIFY|%s|A=%s|B=%s|C=%s\n' "$(short_sha "$REPO" "$CAND")" "$RES_A" "$RES_B" "$RES_C"
echo
echo "可信度提示："
echo "  高 = B 通过 且（A 通过 或 C 通过）；中 = 仅 B 静态通过；低 = B 也 inconclusive。"
echo "  未通过/无法验证的原因必须写进结论，不允许用推测填充。"
