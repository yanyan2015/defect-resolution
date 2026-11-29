#!/usr/bin/env bash
# lib.sh —— defect-resolution 取证脚本的共用函数。
# 只被同目录脚本 source，不单独执行。
# 兼容：Git Bash (MINGW64) / Linux / macOS，bash 4+。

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
  git -C "$repo" rev-parse --verify --quiet "${what}^{commit}" >/dev/null 2>&1 \
    || die "$2 无法解析为 commit: $what"
}

# 把 tag / 分支 / 短 hash / HEAD / HEAD~3 解析成完整 commit；失败返回非 0。
resolve_ref() {
  local repo="$1" ref="$2" out
  [ -n "$ref" ] || return 1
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
# 版本归属：修复 commit 首次出现在哪个发布版本里？
#
# 注意：`git describe --tags --abbrev=0 <commit>` 返回的是**最近的上游 tag**，
# 对「修复落在两个 tag 之间」的情况会给出**上一个** tag —— 也就是那个
# 还带着 bug 的版本。回答「这个 bug 在哪个版本修好的」时这是错的。
#
# 正确算法：找出所有 tag 中**包含**该 commit 的最早发布版本。
#   "包含" = 该 tag 的 commit 是修复 commit 的后代（修复已合入该发布分支）。
#
# 日期语义：用 **tag 的 creatordate**（打标签的时间），不是 commit 的 author
# date —— cherry-pick / backport 会保留原 author date，用它排序会把多年前的
# backport 排错位。
#
# 【分支感知】—— 一个 commit 可能同时被 main 与 stable-1.0 两条发布线包含，
# 而 stable-1.0 的 tag creatordate 可能比 main 的还早（backport 常常晚打 tag）。
# 单纯按 creatordate 排序会把两个**不同发布线**的版本混成一串，
# 于是"上一个版本"可能取到另一条分支上的 tag —— 给出完全错误的升级建议。
#
# 因此这里的顺序一律由 **Git 提交拓扑**决定：
#   1. 先确定"发布线"（release line）：以修复 commit 所在的 first-parent 链为骨架；
#   2. 同一条发布线内的 tag 用祖先关系排序（祖先 = 更早），不用时间；
#   3. 不同发布线之间**不做**先后比较 —— 各自独立给出版本归属。
# 无法唯一判断时输出 ambiguous，而不是猜一个。
# ---------------------------------------------------------------------------

# 输出所有 tag（名字 + commit），按 tag 的 creatordate 从旧到新
list_tags() {
  local repo="$1"
  git -C "$repo" for-each-ref --format='%(refname:short) %(objectname)' \
    --sort=creatordate refs/tags 2>/dev/null
}

# 该 commit 是否已被 tag 包含（tag 是它的后代）
tag_contains() {
  local repo="$1" tag="$2" sha="$3"
  local tcommit
  tcommit=$(git -C "$repo" rev-parse --verify --quiet "${tag}^{commit}") || return 1
  git -C "$repo" merge-base --is-ancestor "$sha" "$tcommit" 2>/dev/null
}

# --- 发布线（release line）建模 ------------------------------------------------
#
# 概念：一个"发布线" = 从某个 tag 出发，沿 **first-parent 链**追溯所经过的 tag 序列。
# 主线（main/master）与各维护分支（stable-X.Y）通常是不同的发布线。
#
# 实现要点：
#   * `git log --first-parent --simplify-by-decoration <tip>` 列出 first-parent 链上
#     所有"带装饰"的提交（tag / branch），并**保持拓扑顺序**（新→旧）。
#     这就是一条发布线上的 tag 序列 —— 完全不依赖时间戳。
#   * 但 `%D` 里 tag 名与 branch 名混在一起，且用 ", " 分隔 —— tag 名本身含逗号
#     或空格时无法安全切分。所以改用 `--format='%H'` 拿到 commit，
#     再用 `git tag --points-at <commit>` 反查该 commit 上的 tag（git 支持
#     附注 tag 的 --points-at，结果可靠）。
#   * 所有 tag 列表一律走**文件**（每行一个 tag），不用空格分隔的字符串 ——
#     tag 名允许含空格与通配符。

# 临时工作目录（供 lib.sh 内部的中间文件使用）
DR_TMP=""
dr_tmpdir() {
  if [ -z "$DR_TMP" ] || [ ! -d "$DR_TMP" ]; then
    DR_TMP=$(mktemp -d 2>/dev/null) || DR_TMP="${TMPDIR:-/tmp}/dr-lib-$$-$RANDOM"
    mkdir -p "$DR_TMP"
  fi
  printf '%s\n' "$DR_TMP"
}

# 取 tag 指向的 commit（附注 tag 要解引用到 ^{commit}）
tag_commit() {
  local repo="$1" tag="$2"
  git -C "$repo" rev-parse --verify --quiet "${tag}^{commit}" 2>/dev/null
}

# tag 的 creatordate（YYYY-MM-DD）—— 用 tag 对象自身的日期，不看 commit 的 author date
tag_date() {
  local repo="$1" tag="$2"
  git -C "$repo" for-each-ref --format='%(creatordate:short)' "refs/tags/$tag" 2>/dev/null
}

# 判断两个 tag 是否在**同一条发布线**上。
#
# 同线 = 两者的 commit 在同一条 first-parent 链上（互为祖先）。
# 异线 = 各自在不同分支上（互不为祖先）。
# 用 first-parent 链判定，避免 merge 把两条线错误地连起来。
same_release_line() {
  local repo="$1" tag_a="$2" tag_b="$3"
  local ca cb
  ca=$(tag_commit "$repo" "$tag_a") || return 1
  cb=$(tag_commit "$repo" "$tag_b") || return 1
  [ -n "$ca" ] && [ -n "$cb" ] || return 1
  git -C "$repo" merge-base --is-ancestor "$ca" "$cb" 2>/dev/null && return 0
  git -C "$repo" merge-base --is-ancestor "$cb" "$ca" 2>/dev/null && return 0
  return 1
}

# 生成一条发布线上的 tag 列表（新→旧，拓扑序），写入文件 $2。
#
# tip：发布线的末端（通常是该线上最新的 tag 的 commit）
# 用 `git log --first-parent --simplify-by-decoration` 拿到 first-parent 链上的
# 装饰点，再对每个 commit 用 `git tag --points-at` 反查 tag 名。
release_line_tags() {
  local repo="$1" tip="$2" out="$3"
  : > "$out"
  [ -n "$tip" ] || return 0
  local c
  while read -r c; do
    [ -n "$c" ] || continue
    local tg
    while read -r tg; do
      [ -n "$tg" ] || continue
      printf '%s\n' "$tg" >> "$out"
    done < <(git -C "$repo" tag --points-at "$c" 2>/dev/null)
  done < <(git -C "$repo" log --first-parent --simplify-by-decoration \
             --format='%H' "$tip" 2>/dev/null)
  return 0
}

# --- 版本归属主入口 -----------------------------------------------------------
#
# 输出全局变量（输出契约 —— 调用方 inspect.sh / collect.sh / verify.sh 读取）：
#   FIRST_CONTAINING_TAG   —— 主发布线上首次包含该修复的 tag（无则空）
#   FIRST_CONTAINING_DATE  —— 该 tag 的 creatordate（YYYY-MM-DD）
#   ALSO_CONTAINING_TAGS   —— 其它发布线上也包含它的 tag（逗号分隔）
#   PREVIOUS_TAG           —— 同一发布线上、修复之前的最近一个 tag
#   RELEASE_LINES          —— 全部发布线的归属描述（多行）
#   AMBIGUOUS_LINES        —— 存在多条发布线时的歧义标记（yes/no）
#   BRANCHES_CONTAINING    —— 包含该修复的分支（逗号分隔）
FIRST_CONTAINING_TAG=""
FIRST_CONTAINING_DATE=""
ALSO_CONTAINING_TAGS=""
PREVIOUS_TAG=""
RELEASE_LINES=""
AMBIGUOUS_LINES="no"
BRANCHES_CONTAINING=""
# shellcheck disable=SC2034  # 输出契约：调用方（inspect.sh/collect.sh/verify.sh）跨文件读取
version_attribution() {
  local repo="$1" sha="$2"
  FIRST_CONTAINING_TAG=""
  FIRST_CONTAINING_DATE=""
  ALSO_CONTAINING_TAGS=""
  PREVIOUS_TAG=""
  RELEASE_LINES=""
  AMBIGUOUS_LINES="no"
  BRANCHES_CONTAINING=""

  local tmp
  tmp=$(dr_tmpdir)
  local contains_file="$tmp/contains.txt"
  : > "$contains_file"

  # 包含该修复的**全部** tag（不分发布线）
  local tag
  while read -r tag; do
    [ -n "$tag" ] || continue
    if tag_contains "$repo" "$tag" "$sha"; then
      printf '%s\n' "$tag" >> "$contains_file"
    fi
  done < <(git -C "$repo" tag --contains "$sha" 2>/dev/null)

  if [ ! -s "$contains_file" ]; then
    return 0
  fi

  # 包含该修复的分支
  BRANCHES_CONTAINING=$(git -C "$repo" branch -a --contains "$sha" 2>/dev/null \
    | sed 's/^[* ] *//' | grep -v '^$' | tr '\n' ',' | sed 's/,$//' || true)

  # --- 把 tag 分组到发布线 ---------------------------------------------------
  # 判据：两个 tag 同线 ⟺ 互为祖先（同一条 first-parent 链）。
  # 算法：以第一个未被归组的 tag 为基准，把与它同线的 tag 收进一组，重复。
  # 每组存一个独立文件（group_1.txt、group_2.txt…）—— tag 名允许含空格与
  # 换行之外的任意字符，用文件分隔比用空白符分隔安全。
  local remaining="$tmp/remaining.txt"
  cp "$contains_file" "$remaining"
  local guard=0 ngroups=0
  while [ -s "$remaining" ]; do
    guard=$((guard+1))
    [ "$guard" -gt 100 ] && break     # 防御：异常仓库不陷入无限循环
    local base=""
    base=$(head -1 "$remaining")
    [ -n "$base" ] || break
    ngroups=$((ngroups+1))
    local group_file="$tmp/group_$ngroups.txt"
    local rest_file="$tmp/rest_$ngroups.txt"
    : > "$group_file"; : > "$rest_file"
    local t
    while read -r t; do
      [ -n "$t" ] || continue
      if [ "$t" = "$base" ] || same_release_line "$repo" "$base" "$t"; then
        printf '%s\n' "$t" >> "$group_file"
      else
        printf '%s\n' "$t" >> "$rest_file"
      fi
    done < "$remaining"
    cp "$rest_file" "$remaining"
  done

  # --- 每条发布线独立给出归属 ------------------------------------------------
  local nlines=0
  local seq_file="$tmp/seq.txt"
  local filt_file="$tmp/filt.txt"
  local gi=1
  while [ "$gi" -le "$ngroups" ]; do
    local line_file="$tmp/group_$gi.txt"
    gi=$((gi+1))
    [ -s "$line_file" ] || continue
    nlines=$((nlines+1))

    # 线内按 first-parent 拓扑排序（新→旧）：
    # 取组内最新的 tag 作为 tip（拓扑上最靠后的那个），
    # 然后沿它的 first-parent 链拿到整条发布线的 tag 序列。
    # "最新"= 不被组内其它 tag 包含的那个。
    local tip="" newest="" t2 tc
    while read -r t2; do
      [ -n "$t2" ] || continue
      tc=$(tag_commit "$repo" "$t2") || continue
      local is_newest=1 other
      while read -r other; do
        [ -n "$other" ] || continue
        [ "$other" = "$t2" ] && continue
        local oc
        oc=$(tag_commit "$repo" "$other") || continue
        # other 是 t2 的后代 → other 更新，t2 不是最新的
        if git -C "$repo" merge-base --is-ancestor "$tc" "$oc" 2>/dev/null; then
          is_newest=0; break
        fi
      done < "$line_file"
      if [ "$is_newest" = "1" ]; then newest="$t2"; break; fi
    done < "$line_file"
    tip=$(tag_commit "$repo" "$newest")

    release_line_tags "$repo" "$tip" "$seq_file"

    # seq 是整条 first-parent 链上的 tag（新→旧），可能含不属于本发布线的 tag。
    # 过滤出与本组同线的 tag，保持拓扑顺序。
    : > "$filt_file"
    local t3
    while read -r t3; do
      [ -n "$t3" ] || continue
      if same_release_line "$repo" "$t3" "$newest" 2>/dev/null; then
        printf '%s\n' "$t3" >> "$filt_file"
      fi
    done < "$seq_file"
    if [ ! -s "$filt_file" ]; then
      # 退化：用组内 tag（组内必然两两同线）
      cp "$line_file" "$filt_file"
    fi

    # 线内：按拓扑序（新→旧）找出**最后一个**包含 fix 的 tag。
    #
    # 关键：序列是"新→旧"，所以越靠后 = 越早。**最后**一个包含 fix 的 tag
    # 才是"首次包含该修复的发布版本"（最早的含修复版本）。
    # 取第一个会得到"最新的含修复版本" —— 那是错的（修复在中间版本时会取到末尾版本）。
    #
    # "上一个仍含缺陷的版本" = 在**首次含修复版本**之前的那个 tag。
    # 由于序列是"新→旧"，"之前"= 更靠后（序列里 index 更大的那个）。
    # 用两遍扫描实现：
    #   第一遍：定位 first（含 fix 的最后一个 tag）的位置；
    #   第二遍：从 first 往后找第一个**不含** fix 的 tag = 上一个含缺陷版本。
    local first="" first_idx=-1 idx=0
    while read -r t3; do
      [ -n "$t3" ] || continue
      tc=$(tag_commit "$repo" "$t3") || continue
      if git -C "$repo" merge-base --is-ancestor "$sha" "$tc" 2>/dev/null; then
        first="$t3"; first_idx=$idx
      fi
      idx=$((idx+1))
    done < "$filt_file"

    local prev=""
    if [ "$first_idx" -ge 0 ]; then
      idx=0
      while read -r t3; do
        [ -n "$t3" ] || continue
        if [ "$idx" -gt "$first_idx" ]; then
          tc=$(tag_commit "$repo" "$t3") || { idx=$((idx+1)); continue; }
          if ! git -C "$repo" merge-base --is-ancestor "$sha" "$tc" 2>/dev/null; then
            prev="$t3"
            break
          fi
        fi
        idx=$((idx+1))
      done < "$filt_file"
    fi

    local date=""
    [ -n "$first" ] && date=$(tag_date "$repo" "$first")

    RELEASE_LINES="${RELEASE_LINES}发布线 $nlines: 修复版本=${first:-(尚未进入任何发布标签)}  上一个含缺陷版本=${prev:-(无)}
"

    if [ "$nlines" = "1" ]; then
      FIRST_CONTAINING_TAG="$first"
      FIRST_CONTAINING_DATE="$date"
      PREVIOUS_TAG="$prev"
    else
      AMBIGUOUS_LINES="yes"
      # 多条发布线：优先取位于默认分支（main/master）的那条作为主发布线；
      # 其余的进 ALSO_CONTAINING_TAGS —— 但绝不把不同发布线的版本混用。
      local is_default=0
      case "$BRANCHES_CONTAINING" in
        *main*|*master*) is_default=1 ;;
      esac
      if [ "$is_default" = "1" ] && [ -z "$FIRST_CONTAINING_TAG" ]; then
        FIRST_CONTAINING_TAG="$first"
        FIRST_CONTAINING_DATE="$date"
        PREVIOUS_TAG="$prev"
      elif [ -n "$first" ]; then
        ALSO_CONTAINING_TAGS="${ALSO_CONTAINING_TAGS:+$ALSO_CONTAINING_TAGS, }$first"
      fi
    fi
  done

  # 若主发布线仍为空（例如修复只在维护分支），退回取第一条线的结果，
  # 但 AMBIGUOUS_LINES 已标记为 yes —— 调用方据此提示"存在多条发布线"。
  if [ -z "$FIRST_CONTAINING_TAG" ] && [ -n "$RELEASE_LINES" ]; then
    local fl
    fl=$(printf '%s' "$RELEASE_LINES" | head -1 | sed 's/.*修复版本=\([^ ]*\).*/\1/')
    if [ -n "$fl" ] && [ "$fl" != "(尚未进入任何发布标签)" ]; then
      FIRST_CONTAINING_TAG="$fl"
      FIRST_CONTAINING_DATE=$(tag_date "$repo" "$fl")
      local pl
      pl=$(printf '%s' "$RELEASE_LINES" | head -1 | sed 's/.*上一个含缺陷版本=\([^ ]*\).*/\1/')
      [ "$pl" != "(无)" ] && PREVIOUS_TAG="$pl"
    fi
  fi
  return 0
}

# 兼容旧调用点：只算"首次包含的 tag"（内部走新的分支感知实现）
# shellcheck disable=SC2034  # 输出契约：调用方（inspect.sh/collect.sh/verify.sh）跨文件读取
first_containing_tag() {
  local repo="$1" sha="$2"
  version_attribution "$repo" "$sha"
}

# 兼容旧调用点：算"上一个仍含缺陷的版本"（与首次包含同一条发布线）
# shellcheck disable=SC2034  # 输出契约：调用方（inspect.sh/verify.sh）跨文件读取
previous_tag() {
  local repo="$1" sha="$2"
  version_attribution "$repo" "$sha"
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
# 问题：--run-cmd 执行的是**用户提供的命令**。它可能永远不返回 ——
#   · 判据在等一个永远不会到来的输入（等网络、等 stdin、跑不完的测试）
#   · 判据启动了守护进程 / 后台服务
#   · 判据进了交互式等待（等用户按回车）
# 没有超时的话，bisect 会一直挂在那个提交上，整个取证流程看起来"卡死"。
#
# 为什么不用 `timeout` 命令：
#   GNU coreutils 的 timeout 在 Linux 上有，macOS **没有**（要 brew 装 coreutils
#   才有 gtimeout），Windows Git Bash 的 coreutils 版本也不保证带。
#   依赖它就等于"部分平台能防卡死、部分平台不能" —— 不能接受。
#   所以这里用 bash 自带的能力实现，行为在所有平台一致。
#
# 核心手法：**进程组**。
#   判据命令经常自己再 fork 子进程（make → cc → ld）。只 kill 顶层进程，
#   孙进程会变成孤儿继续跑 —— 甚至继续持有终端/文件锁，让"杀掉了"变成假象。
#   `set -m` 让后台作业成为**独立进程组的组长**，于是
#   `kill -- -PGID` 能一次性干掉整棵进程树。
#
# 退出码语义（关键）：**超时不是"判据失败"，而是"无法判断"**。
#   判据约定的三态是 0=BAD / 1=GOOD / 125=UNKNOWN。
#   超时 → 125（UNKNOWN），与"编译器没装""依赖缺失"同一类 ——
#   都意味着"我没能在合理时间内得到结论"，**绝不能**当成 GOOD。
#   这与整个项目的取向一致：归因错误比归因失败更糟。
# ---------------------------------------------------------------------------

# 默认截止时间（秒）。优先级：显式参数 > 环境变量 DR_CRITERION_TIMEOUT > 默认值。
DR_CRITERION_TIMEOUT_DEFAULT=300

# 解析截止时间。非法/非正数 → 退回默认值
# （不能让用户写错一个值就把防卡死保护悄悄关掉了）。
# 用法：criterion_timeout [值]
criterion_timeout() {
  local t="${1:-}"
  if [ -z "$t" ]; then t="${DR_CRITERION_TIMEOUT:-}"; fi
  case "$t" in
    ''|*[!0-9]*) t="$DR_CRITERION_TIMEOUT_DEFAULT" ;;
  esac
  [ "$t" -gt 0 ] 2>/dev/null || t="$DR_CRITERION_TIMEOUT_DEFAULT"
  printf '%s\n' "$t"
}

# 杀掉一个进程组（先 TERM 后 KILL）。
# $1 = PGID（进程组 id，通常等于该组组长的 pid）。
kill_process_group() {
  local pgid="$1" sig="${2:-TERM}"
  [ -n "$pgid" ] || return 0
  # `kill -- -PGID` 需要 "--" 挡住以 "-" 开头的参数被当成选项。
  kill -"$sig" -- "-$pgid" 2>/dev/null || kill -"$sig" -"$pgid" 2>/dev/null || true
  # 进程组 kill 失败时的保险：直接杀组长。
  kill -"$sig" "$pgid" 2>/dev/null || true
  return 0
}

# 轮询用的 sleep。优先用小数秒（快），平台不支持时退回 1 秒。
DR_SLEEP_FRACTIONAL="auto"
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

# 在目录 $1 里执行命令 $2，带截止时间 $3（秒）。
#
# stdout：命令的输出（原样）。
# 返回码：命令的真实退出码；超时返回 124（与 coreutils timeout 一致，便于识别）。
# 全局：DR_EXEC_STATUS = ok | timeout
#
# 注意：这里**不**把状态行混进 stdout —— 调用方要分别处理"命令输出"与
#       "执行状态"，否则状态行会污染判据的输出内容。
DR_EXEC_STATUS=""
dr_exec_with_timeout() {
  local dir="$1" cmd="$2" limit="$3"
  local tmpd out_file rc_file pid rc=0
  DR_EXEC_STATUS="error"

  tmpd=$(mktmpdir)
  out_file="$tmpd/out"; rc_file="$tmpd/rc"
  : > "$out_file"; : > "$rc_file"

  # 保存 monitor 状态（set -m 之后要恢复，不能污染调用方的 shell）。
  local had_m=0
  case "$-" in *m*) had_m=1 ;; esac

  set -m
  (
    cd "$dir" 2>/dev/null || { printf '126' > "$rc_file"; exit 126; }
    # 判据在**子 shell** 里跑，退出码写进 rc_file。
    # 用 `bash -c` 而不是 `exec` —— exec 会替换掉当前 shell，
    # 后面的写 rc_file 就没了。
    bash -c "$cmd"
    __dr_rc=$?
    printf '%s' "$__dr_rc" > "$rc_file"
    exit "$__dr_rc"
  ) >"$out_file" 2>&1 </dev/null &
  pid=$!
  [ "$had_m" = "1" ] || set +m

  # 轮询等待。为什么不用 `wait`：命令超时时我们要**主动杀掉**它，
  # `wait` 会一直阻塞。为什么不用 `timeout` 命令：macOS 没有（见上方说明）。
  #
  # 计时用 `SECONDS`（bash 内建整数秒计数器，bash 3.2 就有），
  # 但不能直接改它 —— 那会影响调用方的 shell 状态。
  # 所以这里自己数轮次：每轮 dr_sleep_tick 约 0.2 秒（小数 sleep 不可用时是 1 秒）。
  local ticks=0 tick_limit=$((limit * 5))
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$ticks" -ge "$tick_limit" ]; then
      kill_process_group "$pid" TERM
      # 给一点时间优雅退出；不响应 TERM 的再上 KILL。
      # 最多 5 轮（≈1 秒）—— 判据命令是构建/测试，TERM 后通常能很快收尾；
      # 真的要清理资源也用不了 1 秒。
      local grace=0
      while [ "$grace" -lt 5 ] && kill -0 "$pid" 2>/dev/null; do
        dr_sleep_tick; grace=$((grace+1))
      done
      if kill -0 "$pid" 2>/dev/null; then
        kill_process_group "$pid" KILL
        dr_sleep_tick
      fi
      kill -KILL "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      DR_EXEC_STATUS="timeout"
      cat "$out_file"
      rm -rf "$tmpd" 2>/dev/null || true
      return 124
    fi
    dr_sleep_tick
    ticks=$((ticks+1))
  done

  # 进程已结束 → 取真实退出码。
  # 退出码由子进程自己写进 rc_file（比 `wait` 更可靠：
  # bash 回收后台作业后 wait 的行为在极端情况下不保证）。
  if [ -s "$rc_file" ]; then
    rc=$(tr -dc '0-9' < "$rc_file")
    [ -n "$rc" ] || rc=125
  else
    rc=125
  fi
  wait "$pid" 2>/dev/null || true
  DR_EXEC_STATUS="ok"
  cat "$out_file"
  rm -rf "$tmpd" 2>/dev/null || true
  return "$rc"
}

# ---------------------------------------------------------------------------
# 判据三态判定
#
# 退出码 → 状态（0=BAD 缺陷仍在 / 1=GOOD 缺陷已消失 / 其它=UNKNOWN 无法判断）。
# 超时**归入 UNKNOWN** —— 它表示"我没能在合理时间内得到结论"，
# 绝不等于"缺陷已消失"。
# ---------------------------------------------------------------------------
DR_CRIT_STATUS=""
DR_CRIT_RAW_RC=""
DR_CRIT_TIMED_OUT="no"

dr_criterion_status() {  # $1 = 原始退出码；$2 = timed_out(yes/no)
  DR_CRIT_RAW_RC="$1"
  DR_CRIT_TIMED_OUT="${2:-no}"
  case "$1" in
    0)   DR_CRIT_STATUS="BAD" ;;
    1)   DR_CRIT_STATUS="GOOD" ;;
    *)   DR_CRIT_STATUS="UNKNOWN" ;;
  esac
  return 0
}

# 状态 → git bisect 语义下的退出码（0=good/缺陷仍在，1=bad/缺陷已消失，125=跳过）。
# 与判据三态恰好同向 —— 见 verify.sh 里的说明。
dr_criterion_exit_code() {
  case "$DR_CRIT_STATUS" in
    BAD)  printf '0\n' ;;
    GOOD) printf '1\n' ;;
    *)    printf '125\n' ;;
  esac
}

# 在 $1 目录执行判据命令 $2（截止时间 $3 秒），并按三态判定。
#
# 结果通过全局 DR_CRIT_STATUS / DR_CRIT_RAW_RC / DR_CRIT_TIMED_OUT 传出。
# 返回码：始终为 0 —— **不要**拿它的返回值当判据退出码用
# （判据退出码在 DR_CRIT_RAW_RC 里）。这里固定返回 0 是为了
# 在 `set -e` 下不会误杀调用方。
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
