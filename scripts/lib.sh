#!/usr/bin/env bash
# lib.sh —— defect-resolution 取证脚本的共用函数。
# 只被同目录脚本 source，不单独执行。
# 兼容：Git Bash (MINGW64) / Linux / macOS，bash 3.2+（不使用 Bash 4 专有语法）。

die()  { printf 'ERROR: %s\n' "$*" >&2; exit 2; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
note() { printf '%s\n' "$*" >&2; }

# 冒烟测试脚本自身是否有 bug 的开关：DR_DEBUG=1 会打印每条关键命令
run() {
  if [ "${DR_DEBUG:-0}" = "1" ]; then printf '+ %s\n' "$*" >&2; fi
  "$@"
}

require_git_repo() {
  local repo="$1"
  [ -n "$repo" ] || die "缺少 repo 参数"
  [ -d "$repo" ] || die "仓库目录不存在: $repo"
  git -C "$repo" rev-parse --git-dir >/dev/null 2>&1 || die "不是 git 仓库: $repo"
  git -C "$repo" rev-parse --verify HEAD >/dev/null 2>&1 || die "仓库没有任何提交: $repo"
}

require_commit() {
  local repo="$1" what="$2"
  [ -n "$what" ] || die "缺少 $2 参数"
  case "$what" in -*) die "$2 不能以 '-' 开头（避免被当作 git 选项）: $what" ;; esac
  git -C "$repo" rev-parse --verify --quiet "${what}^{commit}" >/dev/null 2>&1 \
    || die "$2 无法解析为 commit: $what"
}

# 把 tag / 分支 / 短 hash / HEAD / HEAD~3 解析成完整 commit；失败返回非 0。
resolve_ref() {
  local repo="$1" ref="$2" out
  [ -n "$ref" ] || return 1
  # 以 '-' 开头的输入会破坏 git 选项解析（--upload-pack 之类），一律拒绝
  case "$ref" in -*) return 1 ;; esac
  if out=$(git -C "$repo" rev-parse --verify --quiet "${ref}^{commit}"); then
    printf '%s\n' "$out"; return 0
  fi
  if out=$(git -C "$repo" rev-parse --verify --quiet "$ref"); then
    printf '%s\n' "$out"; return 0
  fi
  return 1
}

# 仓库内相对路径：把绝对路径 / Windows 反斜杠路径 / . 前缀转成 git 认识的路径。
rel_path() {
  local repo="$1" p="$2" r
  # 统一成绝对路径比较
  r=$(cd "$repo" && pwd)
  p="${p//\\//}"
  case "$p" in
    "$r"/*) p="${p#"$r"/}" ;;
  esac
  while [ "${p#./}" != "$p" ]; do p="${p#./}"; done
  printf '%s\n' "$p"
}

# X 是否落在 A..B 范围内（是 B 的祖先且不是 A 的祖先）。
# 返回码恒为 0，结果放在全局变量 IN_RANGE=yes|no。
# 这样 `in_range ... && record ...` 这类链在 set -e 下不会因"不在范围内"而终止脚本。
IN_RANGE=no
in_range() {
  local repo="$1" x="$2" a="$3" b="$4"
  IN_RANGE=no
  git -C "$repo" merge-base --is-ancestor "$x" "$b" 2>/dev/null || return 0
  if git -C "$repo" merge-base --is-ancestor "$x" "$a" 2>/dev/null; then return 0; fi
  IN_RANGE=yes
  return 0
}

# in_range 的便捷封装：直接用于 if 条件（内部消化返回码）
in_range_test() {
  in_range "$@"
  [ "$IN_RANGE" = "yes" ]
}

# 统一计数入口：cnt <repo> <A> <B> [git rev-list 额外参数...]
# 注意：range 必须在 pathspec 之前（`rev-list --count -- p A..B` 是无效语法）
cnt() {
  local repo="$1" a="$2" b="$3"; shift 3
  git -C "$repo" rev-list --count "$a..$b" "$@" 2>/dev/null || printf '0'
}

short_sha() { git -C "$1" rev-parse --short "$2" 2>/dev/null; }

# ---------------------------------------------------------------------------
# 版本序列、发布线与版本归属
#
# 术语：
#   * release tag —— 能解引用到 commit 的 tag。annotated tag 必须先落到
#     ^{commit}；指向 blob/tree 的 tag 不是发布版本，跳过。
#   * release line（发布线）—— 从某个 tag 出发沿 first-parent 链得到的版本序列。
#     维护分支与主干即使通过 merge 汇合，也仍是两条发布线。
#   * tag 包含 commit —— tag 指向的 commit 是目标 commit 的后代（普通祖先关系）。
#
# 顺序一律由提交拓扑决定，不使用 creatordate：
#   * 同一条 first-parent 链内，靠前 = 更新、靠后 = 更早；
#   * 不同发布线之间不比较先后。
# ---------------------------------------------------------------------------

# 解析 tag 名（或 refs/tags/...）到 commit。失败返回 1。
resolve_tag_commit() {
  local repo="$1" tag="$2" ref
  [ -n "$tag" ] || return 1
  case "$tag" in
    refs/tags/*) ref="$tag" ;;
    *)           ref="refs/tags/$tag" ;;
  esac
  git -C "$repo" rev-parse --verify --quiet "${ref}^{commit}" 2>/dev/null
}

# 兼容旧函数名
tag_commit() { resolve_tag_commit "$@"; }

# tag 的 creatordate（仅用于展示，不参与排序）
tag_date() {
  local repo="$1" tag="$2" ref
  case "$tag" in
    refs/tags/*) ref="$tag" ;;
    *)           ref="refs/tags/$tag" ;;
  esac
  git -C "$repo" for-each-ref --format='%(creatordate:short)' "$ref" 2>/dev/null
}

# 列出所有可用的发布 tag。输出：tag<TAB>commit<TAB>date
# 只发一次 for-each-ref；annotated tag 取解引用后的 commit。
list_release_tags() {
  local repo="$1" out="${2:-}"
  local td
  td=$(mktmpdir)
  git -C "$repo" for-each-ref \
    --format='%(refname:short)%09%(objecttype)%09%(objectname)%09%(*objecttype)%09%(*objectname)%09%(creatordate:short)' \
    refs/tags 2>/dev/null \
  | awk -F'\t' -v OFS='\t' '
      {
        name=$1; otype=$2; oname=$3; dtype=$4; dname=$5; date=$6
        if (otype == "commit") { print name, oname, date; next }
        if (otype == "tag" && dtype == "commit") { print name, dname, date; next }
        # 嵌套 annotated tag 或 tag→非 commit 对象：交给 bash 逐个解引用
        if (otype == "tag") { print name, "__DR_PEEL__", date; next }
      }' > "$td/raw"
  : > "$td/out"
  local name commit date
  while IFS=$'\t' read -r name commit date; do
    [ -n "$name" ] || continue
    if [ "$commit" = "__DR_PEEL__" ]; then
      commit=$(resolve_tag_commit "$repo" "$name") || continue
    fi
    printf '%s\t%s\t%s\n' "$name" "$commit" "$date" >> "$td/out"
  done < "$td/raw"
  if [ -n "$out" ]; then
    cp "$td/out" "$out"
  else
    cat "$td/out"
  fi
  rm -rf "$td" 2>/dev/null || true
  return 0
}

# 兼容旧调用：输出 tag<TAB>commit（已解引用，不再按 creatordate 排序）
list_tags() {
  list_release_tags "$1" | awk -F'\t' -v OFS='\t' '{print $1, $2}'
}

# 该 tag 是否包含 commit（tag 的 commit 是目标 commit 的后代）
tag_contains() {
  local repo="$1" tag="$2" sha="$3" tcommit
  tcommit=$(resolve_tag_commit "$repo" "$tag") || return 1
  git -C "$repo" merge-base --is-ancestor "$sha" "$tcommit" 2>/dev/null
}

# A 是否在 B 的 first-parent 链上（含 A == B）
is_first_parent_ancestor() {
  local repo="$1" a="$2" b="$3"
  [ -n "$a" ] && [ -n "$b" ] || return 1
  [ "$a" = "$b" ] && return 0
  git -C "$repo" merge-base --is-ancestor "$a" "$b" 2>/dev/null || return 1
  # 用进程替换让 grep 直接从 rev-list 读，避免 set -o pipefail 下
  # grep -q 提前退出导致 rev-list 因 SIGPIPE 返回非 0 而误判“不是祖先”。
  grep -qxF -- "$a" < <(git -C "$repo" rev-list --first-parent "$b" 2>/dev/null)
}

# 两个 tag 是否在同一条发布线（互为 first-parent 祖先关系）。
# 注意：普通 merge-base --is-ancestor 会把被 merge 进来的维护分支
# 错误地并入主线，这里必须用 first-parent 关系。
same_release_line() {
  local repo="$1" tag_a="$2" tag_b="$3"
  local ca cb
  ca=$(resolve_tag_commit "$repo" "$tag_a") || return 1
  cb=$(resolve_tag_commit "$repo" "$tag_b") || return 1
  [ -n "$ca" ] && [ -n "$cb" ] || return 1
  if is_first_parent_ancestor "$repo" "$ca" "$cb"; then return 0; fi
  if is_first_parent_ancestor "$repo" "$cb" "$ca"; then return 0; fi
  return 1
}

# 找出所有发布线的末端（first-parent 意义上的最大 tag commit）。
# 输入 tagsfile 来自 list_release_tags；输出 tip_tag<TAB>tip_commit。
release_line_tips() {
  local repo="$1" tagsfile="$2" out="$3"
  local td
  td=$(mktmpdir)
  cut -f2 "$tagsfile" | awk '!seen[$0]++' > "$td/commits"
  : > "$td/covered"
  : > "$td/tips"

  local c tag
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    # 已经在某条已处理链上 → 它是别人的 first-parent 祖先，不是末端
    if grep -qxF -- "$c" "$td/covered" 2>/dev/null; then continue; fi
    git -C "$repo" rev-list --first-parent "$c" 2>/dev/null > "$td/chain" || : > "$td/chain"
    [ -s "$td/chain" ] || continue
    # 新链若包含已有 tip，说明那个 tip 其实是祖先，撤掉它
    awk -F'\t' -v cf="$td/chain" '
      BEGIN { while ((getline l < cf) > 0) in_chain[l]=1 }
      !($2 in in_chain)
    ' "$td/tips" > "$td/tips.new"
    mv "$td/tips.new" "$td/tips"
    tag=$(awk -F'\t' -v c="$c" '$2 == c { print $1; exit }' "$tagsfile")
    printf '%s\t%s\n' "$tag" "$c" >> "$td/tips"
    # 只记录 tag commit，covered 文件不会随仓库大小膨胀
    grep -Fxf "$td/commits" "$td/chain" >> "$td/covered" 2>/dev/null || true
  done < "$td/commits"

  LC_ALL=C sort -t "$(printf '\t')" -k1,1 "$td/tips" > "$out"
  rm -rf "$td" 2>/dev/null || true
  return 0
}

# 生成一条发布线上的 tag 序列（新→旧）。输出：tag<TAB>commit<TAB>date
release_line_tags() {
  local repo="$1" tip="$2" out="$3" tagsfile="${4:-}"
  local td tf
  td=$(mktmpdir)
  tf="$td/tags"
  if [ -n "$tagsfile" ] && [ -s "$tagsfile" ]; then
    cp "$tagsfile" "$tf"
  else
    list_release_tags "$repo" "$tf"
  fi
  : > "$out"
  [ -n "$tip" ] || { rm -rf "$td" 2>/dev/null || true; return 0; }
  git -C "$repo" rev-list --first-parent "$tip" 2>/dev/null > "$td/chain" || : > "$td/chain"
  awk -F'\t' -v OFS='\t' '
    NR == FNR { order[$1]=FNR; next }
    ($2 in order) { print order[$2], $1, $2, $3 }
  ' "$td/chain" "$tf" \
  | LC_ALL=C sort -t "$(printf '\t')" -k1,1n -k2,2 \
  | cut -f2- > "$out"
  rm -rf "$td" 2>/dev/null || true
  return 0
}

# 在一条新→旧的发布线里找首次包含指定 commit 的 tag。
# 输入：linefile（release_line_tags 输出）、contained（包含该 commit 的 tag 名，每行一个）
# 输出：first_tag<TAB>first_commit<TAB>first_date<TAB>previous_tag
# 找不到返回 1。
find_first_fixed_release() {
  local linefile="$1" contained="$2"
  local first_tag="" first_commit="" first_date="" prev=""
  local tag commit date
  while IFS=$'\t' read -r tag commit date; do
    [ -n "$tag" ] || continue
    if grep -qxF -- "$tag" "$contained" 2>/dev/null; then
      if [ -z "$first_commit" ]; then
        first_tag="$tag"; first_commit="$commit"; first_date="$date"
      elif [ "$commit" != "$first_commit" ]; then
        # 序列新→旧：越靠后越早，覆盖为更早的边界
        first_tag="$tag"; first_commit="$commit"; first_date="$date"
        prev=""
      fi
    elif [ -n "$first_commit" ] && [ -z "$prev" ]; then
      prev="$tag"
    fi
  done < "$linefile"
  [ -n "$first_tag" ] || return 1
  printf '%s\t%s\t%s\t%s\n' "$first_tag" "$first_commit" "$first_date" "$prev"
  return 0
}

# 选出与 [bad, good] 相关的发布线，并把每条线上的 tag 过滤成旧→新序列。
#
# 用法：select_release_lines <repo> <bad_sha> <good_sha> <all_versions:0|1> <outdir>
# 输出：$outdir/line_N.tsv（tag<TAB>commit<TAB>date，旧→新）、$outdir/line_N.tip
# 全局：DR_LINE_COUNT
#
# 选线规则：
#   1. good 是某条线上的 tag commit → 该线；
#   2. 否则该线末端（tip）是 good 的 first-parent 祖先 → 该线；
#   3. 都没有命中时，退回“线上存在落在区间内的 tag”的发布线。
DR_LINE_COUNT=0
select_release_lines() {
  local repo="$1" bad="$2" good="$3" all="$4" outdir="$5"
  DR_LINE_COUNT=0
  mkdir -p "$outdir"
  rm -f "$outdir"/line_*.tsv "$outdir"/line_*.tip 2>/dev/null || true

  local td
  td=$(mktmpdir)
  list_release_tags "$repo" "$td/tags"
  if [ ! -s "$td/tags" ]; then
    rm -rf "$td" 2>/dev/null || true
    return 0
  fi
  release_line_tips "$repo" "$td/tags" "$td/tips"

  if [ "$all" != "1" ]; then
    git -C "$repo" for-each-ref --merged="$good" --format='%(refname:short)' refs/tags 2>/dev/null > "$td/merged_good" || : > "$td/merged_good"
    git -C "$repo" for-each-ref --merged="$bad" --format='%(refname:short)' refs/tags 2>/dev/null > "$td/merged_bad" || : > "$td/merged_bad"
    git -C "$repo" tag --points-at "$bad" 2>/dev/null > "$td/at_bad" || : > "$td/at_bad"
  fi

  # 第一遍：保存每条线的完整 tag 序列并判定是否选中
  local idx=0 selected_file="$td/selected"
  : > "$selected_file"
  local tip_tag tip_commit
  while IFS=$'\t' read -r tip_tag tip_commit; do
    [ -n "$tip_commit" ] || continue
    idx=$((idx+1))
    release_line_tags "$repo" "$tip_commit" "$td/line_$idx.raw" "$td/tags"
    [ -s "$td/line_$idx.raw" ] || continue
    printf '%s\t%s\n' "$tip_tag" "$tip_commit" > "$td/line_$idx.tip"
    local take=0
    if [ "$all" = "1" ]; then
      take=1
    else
      if awk -F'\t' -v g="$good" '$2 == g { found=1 } END { exit !found }' "$td/line_$idx.raw"; then
        take=1
      elif is_first_parent_ancestor "$repo" "$tip_commit" "$good"; then
        take=1
      fi
    fi
    [ "$take" = "1" ] && printf '%s\n' "$idx" >> "$selected_file"
  done < "$td/tips"

  # 没有任何一条线通过 good 选中（good 是区间内一个无 tag 的提交）：
  # 退回按“区间内有 tag”选线。
  if [ "$all" != "1" ] && [ ! -s "$selected_file" ]; then
    local i=1
    while [ "$i" -le "$idx" ]; do
      if [ -s "$td/line_$i.raw" ]; then
        if awk -F'\t' -v fg="$td/merged_good" -v fb="$td/merged_bad" -v fa="$td/at_bad" '
          FILENAME == fg { good[$0]=1; next }
          FILENAME == fb { bad[$0]=1; next }
          FILENAME == fa { atbad[$0]=1; next }
          {
            if (($1 in good) && (!($1 in bad) || ($1 in atbad))) { found=1; exit }
          }
          END { exit !found }
        ' "$td/merged_good" "$td/merged_bad" "$td/at_bad" "$td/line_$i.raw"; then
          printf '%s\n' "$i" >> "$selected_file"
        fi
      fi
      i=$((i+1))
    done
  fi

  # 第二遍：过滤区间、反转为旧→新、按序列去重
  local seen="$td/seen"; : > "$seen"
  local n=0
  while IFS= read -r idx; do
    [ -n "$idx" ] || continue
    [ -s "$td/line_$idx.raw" ] || continue
    local filtered="$td/line_$idx.filtered"
    if [ "$all" = "1" ]; then
      cp "$td/line_$idx.raw" "$filtered"
    else
      awk -F'\t' -v OFS='\t' -v fg="$td/merged_good" -v fb="$td/merged_bad" -v fa="$td/at_bad" '
        FILENAME == fg { good[$0]=1; next }
        FILENAME == fb { bad[$0]=1; next }
        FILENAME == fa { atbad[$0]=1; next }
        {
          tag=$1
          if (!(tag in good)) next
          if ((tag in bad) && !(tag in atbad)) next
          print tag, $2, $3
        }
      ' "$td/merged_good" "$td/merged_bad" "$td/at_bad" "$td/line_$idx.raw" > "$filtered"
    fi
    [ -s "$filtered" ] || continue
    # 新→旧 反转为 旧→新；同一 commit 上的多个 tag 保持 tag 名升序
    awk -F'\t' -v OFS='\t' '
      { if (!($2 in pos)) pos[$2]=++n; print pos[$2], $0 }
    ' "$filtered" \
    | LC_ALL=C sort -t "$(printf '\t')" -k1,1nr -k2,2 \
    | cut -f2- > "$td/line_$idx.asc"
    [ -s "$td/line_$idx.asc" ] || continue
    local key
    key=$(cut -f1 "$td/line_$idx.asc" | awk '{ printf "%s%s", sep, $0; sep=" " } END { print "" }')
    if grep -qxF -- "$key" "$seen" 2>/dev/null; then continue; fi
    printf '%s\n' "$key" >> "$seen"
    n=$((n+1))
    cp "$td/line_$idx.asc" "$outdir/line_$n.tsv"
    cp "$td/line_$idx.tip" "$outdir/line_$n.tip"
  done < "$selected_file"

  # shellcheck disable=SC2034  # 输出契约：调用方读取
  DR_LINE_COUNT=$n
  rm -rf "$td" 2>/dev/null || true
  return 0
}

# --- 版本归属主入口 -----------------------------------------------------------
#
# 输出契约（调用方读取）：
#   FIRST_CONTAINING_TAG  首次包含该修复的发布版本（仅发布线唯一时非空）
#   FIRST_CONTAINING_DATE 该 tag 的 creatordate
#   ALSO_CONTAINING_TAGS  其它发布线上首次包含修复的版本（逗号分隔）
#   PREVIOUS_TAG          同一发布线上、修复之前的最近一个 tag
#   RELEASE_LINES         所有包含该修复的发布线明细（多行）
#   AMBIGUOUS_LINES       yes = 多条发布线给出不同结果，不能择一
#   BRANCHES_CONTAINING   包含该修复的分支
#   RELEASE_LINE_COUNT    包含该修复的发布线条数
FIRST_CONTAINING_TAG=""
FIRST_CONTAINING_DATE=""
ALSO_CONTAINING_TAGS=""
PREVIOUS_TAG=""
RELEASE_LINES=""
AMBIGUOUS_LINES="no"
BRANCHES_CONTAINING=""
RELEASE_LINE_COUNT=0
# shellcheck disable=SC2034  # 输出契约：调用方跨文件读取
version_attribution() {
  local repo="$1" sha="$2"
  FIRST_CONTAINING_TAG=""
  FIRST_CONTAINING_DATE=""
  ALSO_CONTAINING_TAGS=""
  PREVIOUS_TAG=""
  RELEASE_LINES=""
  AMBIGUOUS_LINES="no"
  BRANCHES_CONTAINING=""
  RELEASE_LINE_COUNT=0

  local td
  td=$(mktmpdir)
  list_release_tags "$repo" "$td/tags"
  [ -s "$td/tags" ] || { rm -rf "$td" 2>/dev/null || true; return 0; }

  git -C "$repo" for-each-ref --contains "$sha" --format='%(refname:short)' refs/tags 2>/dev/null > "$td/contained" || : > "$td/contained"
  if [ ! -s "$td/contained" ]; then
    rm -rf "$td" 2>/dev/null || true
    return 0
  fi

  BRANCHES_CONTAINING=$(git -C "$repo" branch -a --contains "$sha" 2>/dev/null \
    | sed 's/^[* ] *//' | grep -v '^$' | tr '\n' ',' | sed 's/,$//' || true)

  release_line_tips "$repo" "$td/tags" "$td/tips"
  local n=0 distinct=0
  local uniq_first="" uniq_date="" uniq_prev=""
  local tip_tag tip_commit
  while IFS=$'\t' read -r tip_tag tip_commit; do
    [ -n "$tip_commit" ] || continue
    release_line_tags "$repo" "$tip_commit" "$td/line" "$td/tags"
    [ -s "$td/line" ] || continue
    local res first commit date prev
    res=$(find_first_fixed_release "$td/line" "$td/contained") || continue
    IFS=$'\t' read -r first commit date prev <<< "$res"
    n=$((n+1))
    RELEASE_LINES="${RELEASE_LINES}发布线 ${n}（tip ${tip_tag}）: 修复版本=${first}  上一个含缺陷版本=${prev:-(无)}
"
    if [ -z "$uniq_first" ]; then
      uniq_first="$first"; uniq_date="$date"; uniq_prev="$prev"; distinct=1
    elif [ "$first" != "$uniq_first" ] || [ "$prev" != "$uniq_prev" ]; then
      distinct=$((distinct+1))
      ALSO_CONTAINING_TAGS="${ALSO_CONTAINING_TAGS:+$ALSO_CONTAINING_TAGS, }$first"
    fi
  done < "$td/tips"

  RELEASE_LINE_COUNT=$n
  if [ "$n" -eq 1 ]; then
    FIRST_CONTAINING_TAG="$uniq_first"
    FIRST_CONTAINING_DATE="$uniq_date"
    PREVIOUS_TAG="$uniq_prev"
  elif [ "$n" -gt 1 ]; then
    if [ "$distinct" -eq 1 ]; then
      # 多条线共享同一历史边界（例如修复早于分支点），结论一致
      FIRST_CONTAINING_TAG="$uniq_first"
      FIRST_CONTAINING_DATE="$uniq_date"
      PREVIOUS_TAG="$uniq_prev"
    else
      AMBIGUOUS_LINES="yes"
      # 不回填 FIRST_CONTAINING_TAG：调用方按 RELEASE_LINES 分别展示
    fi
  fi
  rm -rf "$td" 2>/dev/null || true
  return 0
}

# 兼容旧调用点
# shellcheck disable=SC2034  # 输出契约：调用方跨文件读取
first_containing_tag() {
  version_attribution "$1" "$2"
}

# shellcheck disable=SC2034  # 输出契约：调用方跨文件读取
previous_tag() {
  version_attribution "$1" "$2"
}

subject_of() { git -C "$1" log -1 --format=%s "$2" 2>/dev/null; }

date_of() { git -C "$1" log -1 --format=%ad --date=short "$2" 2>/dev/null; }

nearest_tag() {
  local t
  t=$(git -C "$1" describe --tags --abbrev=0 "$2" 2>/dev/null) && printf '%s\n' "$t" || printf '(none)\n'
}

# blame --line-porcelain 输出 → 每行 "final_lineno<TAB>sha"
# 用法：blame_lines <repo> <rev> <path>
blame_lines() {
  local repo="$1" rev="$2" path="$3"
  git -C "$repo" blame --line-porcelain "$rev" -- "$path" 2>/dev/null | awk '
    /^[0-9a-f]{40} / { sha=$1; fl=$3; n=$4; for (i = 0; i < n; i++) print (fl+i) "\t" sha; next }
  '
}

# blame --line-porcelain 输出 → "final_lineno<TAB>sha<TAB>行内容"
# 用法：blame_full <repo> <rev> <path>
blame_full() {
  local repo="$1" rev="$2" path="$3"
  git -C "$repo" blame --line-porcelain "$rev" -- "$path" 2>/dev/null | awk '
    /^[0-9a-f]{40} / { sha=$1; fl=$3; n=$4; idx=0; next }
    /^\t/            { print (fl+idx) "\t" sha "\t" substr($0, 2); idx++; next }
  '
}

# 正则元字符转义（给 git log -G 用）
re_escape() { printf '%s' "$1" | sed 's/[][\.^$*+?(){}|]/\\&/g'; }

# 临时目录（Windows 下 mktemp -d 可用）
mktmpdir() {
  local d
  d=$(mktemp -d 2>/dev/null) || d="${TMPDIR:-/tmp}/dr-$$-$RANDOM"
  mkdir -p "$d"
  printf '%s\n' "$d"
}

# ---------------------------------------------------------------------------
# 带截止时间执行判据命令
#
# 使用 bash 进程组（set -m + kill -- -PGID）而不是 coreutils timeout：
# macOS 默认没有 timeout，Windows Git Bash 也不保证提供。后台子 shell 把
# 判据真实退出码写入文件，避免依赖 wait 的返回码。
#
# 退出码约定：0=BAD、1=GOOD、其它=UNKNOWN；超时返回 124 并标记为 timeout，
# 由调用方映射为 UNKNOWN。
# ---------------------------------------------------------------------------

# 默认截止时间（秒）。优先级：显式参数 > 环境变量 DR_CRITERION_TIMEOUT > 默认值。
DR_CRITERION_TIMEOUT_DEFAULT=300

# 解析截止时间：显式参数优先，其次环境变量 DR_CRITERION_TIMEOUT，最后默认值。
# 非法值返回 2 并报错，不静默回退。
criterion_timeout() {
  local t="${1:-}" src="--timeout"
  if [ -z "$t" ]; then
    t="${DR_CRITERION_TIMEOUT:-}"
    src="环境变量 DR_CRITERION_TIMEOUT"
  fi
  if [ -n "$t" ]; then
    case "$t" in
      ''|*[!0-9]*) printf 'ERROR: %s 必须是正整数秒数: %s\n' "$src" "$t" >&2; return 2 ;;
    esac
    if [ "$t" -le 0 ] 2>/dev/null; then
      printf 'ERROR: %s 必须大于 0: %s\n' "$src" "$t" >&2; return 2
    fi
  else
    t="$DR_CRITERION_TIMEOUT_DEFAULT"
  fi
  printf '%s\n' "$t"
}

# 杀掉一个进程组（先 TERM 后 KILL）。
# $1 = PGID（进程组 id，通常等于该组组长的 pid）。
DR_KILL_FALLBACK=""
# shellcheck disable=SC2034  # 诊断状态：调用方/测试读取（leader-only|failed）
kill_process_group() {
  local pgid="$1" sig="${2:-TERM}"
  DR_KILL_FALLBACK=""
  [ -n "$pgid" ] || return 0
  # `kill -- -PGID` 需要 "--" 挡住以 "-" 开头的参数被当成选项。
  if kill -"$sig" -- "-$pgid" 2>/dev/null; then
    return 0
  fi
  if kill -"$sig" -"$pgid" 2>/dev/null; then
    return 0
  fi
  # 组 kill 失败的平台（例如不支持负数 PGID 的受限 Git Bash）退化到杀组长
  if kill -"$sig" "$pgid" 2>/dev/null; then
    DR_KILL_FALLBACK="leader-only"
    warn "无法按进程组向 PGID ${pgid} 发送 ${sig}，已降级为只终止组长进程；其子进程可能仍未退出"
    return 0
  fi
  # 进程已经退出不是错误；只有仍存活却无法终止时才报告失败。
  if kill -0 "$pgid" 2>/dev/null; then
    DR_KILL_FALLBACK="failed"
    warn "无法终止 PGID ${pgid}（信号 ${sig}，进程仍存活）—— 可能权限不足"
  fi
  return 0
}

# 轮询用的 sleep。优先用小数秒（快），平台不支持时退回 1 秒。
# 允许显式设置 yes/no 以便回归测试模拟“小数 sleep 不可用”的平台。
DR_SLEEP_FRACTIONAL="${DR_SLEEP_FRACTIONAL:-auto}"
case "$DR_SLEEP_FRACTIONAL" in
  yes|no|auto) ;;
  *) DR_SLEEP_FRACTIONAL="auto" ;;
esac
dr_sleep_tick() {
  case "$DR_SLEEP_FRACTIONAL" in
    yes) sleep 0.2; return 0 ;;
    no)  sleep 1;   return 0 ;;
  esac
  if sleep 0.2 2>/dev/null; then
    DR_SLEEP_FRACTIONAL="yes"
  else
    DR_SLEEP_FRACTIONAL="no"
    sleep 1
  fi
}

# 当前正在运行的判据进程组（由 dr_exec_with_timeout 维护）；用于信号清理。
DR_ACTIVE_PGID=""
dr_kill_active() {
  if [ -n "${DR_ACTIVE_PGID:-}" ]; then
    kill_process_group "$DR_ACTIVE_PGID" TERM
    kill_process_group "$DR_ACTIVE_PGID" KILL
    DR_ACTIVE_PGID=""
  fi
  return 0
}

# 在目录 $1 执行命令 $2，截止时间 $3 秒。
# stdout 原样输出命令内容；返回命令真实退出码，超时返回 124。
# 全局：DR_EXEC_STATUS=ok|timeout，DR_ACTIVE_PGID=当前进程组。
# 调用方在 set -e 下应使用 dr_run_criterion（固定返回 0）。
DR_EXEC_STATUS=""
dr_exec_with_timeout() {
  local dir="$1" cmd="$2" limit="$3"
  local tmpd out_file rc_file pid rc=0
  DR_EXEC_STATUS=""

  tmpd=$(mktmpdir)
  out_file="$tmpd/out"; rc_file="$tmpd/rc"
  : > "$out_file"; : > "$rc_file"

  # 保存 monitor 状态（set -m 之后要恢复，不能污染调用方的 shell）。
  local had_m=0
  case "$-" in *m*) had_m=1 ;; esac

  set -m
  (
    cd "$dir" 2>/dev/null || { printf '126' > "$rc_file"; exit 126; }
    # 子 shell 执行判据，并把真实退出码写入 rc_file
    bash -c "$cmd"
    __dr_rc=$?
    printf '%s' "$__dr_rc" > "$rc_file"
    exit "$__dr_rc"
  ) >"$out_file" 2>&1 </dev/null &
  pid=$!
  DR_ACTIVE_PGID="$pid"
  [ "$had_m" = "1" ] || set +m

  # 基于实际经过秒数判断截止时间（Bash 内建 SECONDS）。
  # 不能用固定 tick 数：小数 sleep 不可用时每次 tick 是 1 秒，固定 5 tick/秒
  # 会把 --timeout 60 变成 300 秒。
  local start_s=$SECONDS
  while kill -0 "$pid" 2>/dev/null; do
    if [ $((SECONDS - start_s)) -ge "$limit" ]; then
      kill_process_group "$pid" TERM
      # 最多等待约 1 秒让 TERM 生效（同样按实际时间，不按 tick 数）
      local grace_start=$SECONDS
      while kill -0 "$pid" 2>/dev/null && [ $((SECONDS - grace_start)) -lt 1 ]; do
        dr_sleep_tick
      done
      if kill -0 "$pid" 2>/dev/null; then
        kill_process_group "$pid" KILL
        dr_sleep_tick
      fi
      # 兜底：只有组长仍存活时才补发 KILL，避免对已退出进程重复发信号
      if kill -0 "$pid" 2>/dev/null; then
        kill -KILL "$pid" 2>/dev/null || true
      fi
      wait "$pid" 2>/dev/null || true
      DR_EXEC_STATUS="timeout"
      DR_ACTIVE_PGID=""
      cat "$out_file"
      rm -rf "$tmpd" 2>/dev/null || true
      return 124
    fi
    dr_sleep_tick
  done

  # 从 rc_file 取真实退出码；没有写入按 125 处理
  if [ -s "$rc_file" ]; then
    rc=$(tr -dc '0-9' < "$rc_file")
    [ -n "$rc" ] || rc=125
  else
    rc=125
  fi
  wait "$pid" 2>/dev/null || true
  DR_ACTIVE_PGID=""
  DR_EXEC_STATUS="ok"
  cat "$out_file"
  rm -rf "$tmpd" 2>/dev/null || true
  return "$rc"
}

# 判据三态判定：0=BAD，1=GOOD，其它=UNKNOWN（含超时）
DR_CRIT_STATUS=""
# shellcheck disable=SC2034  # 输出契约：调用方读取
DR_CRIT_RAW_RC=""
# shellcheck disable=SC2034  # 输出契约：调用方读取
DR_CRIT_TIMED_OUT="no"

dr_criterion_status() {  # $1 = 原始退出码；$2 = timed_out(yes/no)
  # shellcheck disable=SC2034  # 输出契约：调用方读取
  DR_CRIT_RAW_RC="$1"
  # shellcheck disable=SC2034  # 输出契约：调用方读取
  DR_CRIT_TIMED_OUT="${2:-no}"
  case "$1" in
    0)   DR_CRIT_STATUS="BAD" ;;
    1)   DR_CRIT_STATUS="GOOD" ;;
    *)   DR_CRIT_STATUS="UNKNOWN" ;;
  esac
  return 0
}

# 三态到 git bisect 退出码的映射
dr_criterion_exit_code() {
  case "$DR_CRIT_STATUS" in
    BAD)  printf '0\n' ;;
    GOOD) printf '1\n' ;;
    *)    printf '125\n' ;;
  esac
}

# 执行判据并设置 DR_CRIT_STATUS / DR_CRIT_RAW_RC / DR_CRIT_TIMED_OUT。
# 始终返回 0，便于在 set -e 下调用。
dr_run_criterion() {
  local dir="$1" cmd="$2" limit="$3" rc=0
  dr_exec_with_timeout "$dir" "$cmd" "$limit" || rc=$?
  if [ "$DR_EXEC_STATUS" = "timeout" ]; then
    dr_criterion_status 124 yes
  else
    dr_criterion_status "$rc" no
  fi
  return 0
}
