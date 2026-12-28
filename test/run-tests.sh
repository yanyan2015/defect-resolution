#!/usr/bin/env bash
# test/run-tests.sh —— 取证脚本的回归测试。
#
# 用法：
#   bash test/run-tests.sh              # 跑全部场景
#   bash test/run-tests.sh line_drift   # 只跑名字匹配的场景
#
# 每个场景自己构造一个临时 fixture 仓库（含"噪声提交"），然后断言取证脚本的结论。
# 断言必须同时包含正向（真修复能找到）和反向（噪声不该进候选）—— 只测正向的用例
# 发现不了排序错误，而真实事故往往正是"真修复被噪声挤下去"。
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
# 必须绝对路径：场景里的 fixture 会 cd 到别处，相对路径会失效
S="$ROOT/scripts"

PASS=0; FAIL=0; SKIP=0
FAILED_NAMES=""
FAILED_MSGS=""
FILTER="${1:-}"

RED=$'\033[31m'; GREEN=$'\033[32m'; DIM=$'\033[2m'; OFF=$'\033[0m'
[ -t 1 ] || { RED=""; GREEN=""; DIM=""; OFF=""; }

WORKROOT=$(mktemp -d)
cleanup() { rm -rf "$WORKROOT"; }
trap cleanup EXIT

# python 解释器：macOS 只有 python3（没有 python），Windows 常见 python。
# 取不到就置空 —— 依赖 python 的断言会跳过而不是误报失败。
PY=""
for cand in python3 python; do
  if command -v "$cand" >/dev/null 2>&1; then PY="$cand"; break; fi
done

# --- 测试框架 -----------------------------------------------------------------
CURRENT=""

# mark_done：场景收尾 —— 有失败则把场景名记入 FAILED_NAMES（汇总用）。
# 所有场景块统一以 "mark_done; fi" 或 "cd "$ROOT"; mark_done; fi" 收尾。
mark_done() {
  [ "${CURRENT_FAIL:-0}" = "1" ] && FAILED_NAMES="$FAILED_NAMES $CURRENT"
  CURRENT_FAIL=0
  return 0
}

scenario() {
  CURRENT="$1"; CURRENT_FAIL=0
  if [ -n "$FILTER" ] && [[ "$CURRENT" != *"$FILTER"* ]]; then SKIP=$((SKIP+1)); return 1; fi
  printf '%s▸ %s%s\n' "$DIM" "$CURRENT" "$OFF"
  return 0
}

ok()   { PASS=$((PASS+1)); printf '  %s✓%s %s\n' "$GREEN" "$OFF" "$1"; }
bad()  { FAIL=$((FAIL+1)); CURRENT_FAIL=1; FAILED_MSGS="${FAILED_MSGS}${FAILED_MSGS:+; }$1"; printf '  %s✗%s %s\n' "$RED" "$OFF" "$1"; printf '::error title=Regression test failed::%s\n' "$1"; }
info() { printf '    %s%s%s\n' "$DIM" "$1" "$OFF"; }

# 不用 `printf ... | grep -q`：调用方 set -o pipefail 且 haystack 大于管道缓冲区时，
# grep 提前退出会让 printf 收到 SIGPIPE，整个管道变成非 0（macOS 管道缓冲区较小）。
assert_contains() {
  local haystack="$1" needle="$2" msg="$3"
  if [[ "$haystack" == *"$needle"* ]]; then ok "$msg"; else bad "$msg (未找到 '$needle')"; fi
}

assert_not_contains() {
  local haystack="$1" needle="$2" msg="$3"
  if [[ "$haystack" == *"$needle"* ]]; then bad "$msg (不该出现 '$needle')"; else ok "$msg"; fi
}

# 候选表里是否有一行以 CAND|<sha>| 开头（纯 Bash，避免依赖不同 grep 的 ERE 转义）
_has_candidate_line() {
  local out="$1" sha="$2" line
  while IFS= read -r line; do
    case "$line" in
      "CAND|${sha}|"*) return 0 ;;
    esac
  done <<< "$out"
  return 1
}

# 断言真修复在候选表里
assert_candidate() {
  local out="$1" sha="$2" msg="$3"
  if _has_candidate_line "$out" "$sha"; then ok "$msg"; else bad "$msg (候选表里没有 $sha)"; fi
}

# 断言噪声提交**不在**候选表里（至少不在 --min-weight 2 及以上）
assert_no_candidate() {
  local out="$1" sha="$2" msg="$3"
  if _has_candidate_line "$out" "$sha"; then bad "$msg ($sha 不该进候选)"; else ok "$msg"; fi
}

# 断言某提交**排在**另一提交之后（用于"弱信号提交可以有，但不能排在真修复前面"）
assert_ranked_below() {
  local out="$1" lower="$2" higher="$3" msg="$4"
  local i_lo="" i_hi="" ln=0 line
  while IFS= read -r line; do
    ln=$((ln+1))
    case "$line" in
      "CAND|${lower}|"*)  [ -z "$i_lo" ] && i_lo=$ln ;;
      "CAND|${higher}|"*) [ -z "$i_hi" ] && i_hi=$ln ;;
    esac
  done <<< "$out"
  if [ -z "$i_lo" ]; then ok "${msg}（$lower 未进入候选表）"; return; fi
  if [ -z "$i_hi" ]; then bad "${msg}（$higher 不在候选表里，无法比较）"; return; fi
  if [ "$i_lo" -gt "$i_hi" ]; then ok "$msg"; else bad "${msg}（$lower 排在了 $higher 前面）"; fi
}

# 断言候选表里第一个（权重最高）的就是期望的提交
assert_top_candidate() {
  local out="$1" sha="$2" msg="$3"
  local top="" line rest
  while IFS= read -r line; do
    case "$line" in
      "CAND|"*)
        rest=${line#CAND|}
        top=${rest%%|*}
        break
        ;;
    esac
  done <<< "$out"
  if [ "$top" = "$sha" ]; then ok "$msg"; else bad "$msg (第一候选是 ${top}，期望 $sha)"; fi
}

# --- fixture 工具 -------------------------------------------------------------
new_repo() {
  local name="$1"
  local dir="$WORKROOT/$name"
  mkdir -p "$dir/src" "$dir/include"
  cd "$dir" || exit 1
  git init -q -b main .
  git config user.email test@test
  git config user.name "Test User"
  git config commit.gpgsign false
  # 固定行尾处理，避免 Windows 的 autocrlf 让 cherry-pick / checkout 产生差异
  git config core.autocrlf false
  printf '%s' "$dir"
}

short_of() { git -C "$1" rev-parse --short "$2"; }
full_of()  { git -C "$1" rev-parse "$2"; }

# ============================================================================
# 场景 1：基础场景 —— 修复 + 噪声提交 + 文档提交
# ============================================================================
if scenario "basic_fix_with_noise"; then
  REPO=$(new_repo basic)
  cd "$REPO" || exit 1
  cat > src/foo.c <<'EOF'
#include <stdio.h>
#include <string.h>
int foo(int x) {
    char buf[16];
    const char *s = getenv("NAME");
    strcpy(buf, s);
    return x + (int)strlen(buf);
}
EOF
  git add -A >/dev/null; git commit -qm "v1: initial implementation"
  git tag v1.0

  # 噪声：改了同文件的无关部分
  cat > src/foo.c <<'EOF'
#include <stdio.h>
#include <string.h>
int foo(int x) {
    char buf[16];
    const char *s = getenv("NAME");
    strcpy(buf, s);
    return x + (int)strlen(buf);
}
// helper added later
EOF
  git commit -qam "chore: add trailing comment"
  NOISE1=$(git rev-parse HEAD)

  # 文档提交
  echo "docs" > README.md; git add -A >/dev/null; git commit -qm "docs: add README"
  DOC=$(git rev-parse HEAD)

  # 真修复
  cat > src/foo.c <<'EOF'
#include <stdio.h>
#include <string.h>
int foo(int x) {
    char buf[16];
    const char *s = getenv("NAME");
    if (s == NULL) {
        s = "";
    }
    strncpy(buf, s, sizeof(buf) - 1);
    buf[sizeof(buf) - 1] = '\0';
    return x + (int)strlen(buf);
}
EOF
  git commit -qam "fix: null-check getenv result and bound copy in foo() (fixes #42)"
  FIXC=$(git rev-parse HEAD)
  git tag v2.0

  cat > /tmp/dr_test_fixed.txt <<'EOF'
    if (s == NULL) {
    strncpy(buf, s, sizeof(buf) - 1);
EOF
  cat > /tmp/dr_test_err.txt <<'EOF'
src/foo.c:7: error: null pointer dereference in strcpy
See issue #42
EOF
  OUT=$(bash "$S/collect.sh" "$REPO" v1.0 v2.0 --path src/foo.c --range 5,8 \
        --fixed /tmp/dr_test_fixed.txt --error-file /tmp/dr_test_err.txt \
        --sym strcpy --sym strncpy --min-weight 2 2>&1)
  RC=$?
  [ $RC -eq 0 ] && ok "collect.sh 正常退出" || bad "collect.sh 退出码 $RC"
  assert_candidate      "$OUT" "$(short_of "$REPO" "$FIXC")"  "真修复在候选里"
  assert_top_candidate  "$OUT" "$(short_of "$REPO" "$FIXC")"  "真修复排第一"
  # 噪声提交确实改过这个文件，所以它可以以弱信号出现在候选表里 ——
  # 但绝不能排在真修复前面。断言"排位"而不是"不存在"。
  assert_ranked_below   "$OUT" "$(short_of "$REPO" "$NOISE1")" "$(short_of "$REPO" "$FIXC")" "噪声提交排在真修复之后"
  assert_no_candidate   "$OUT" "$(short_of "$REPO" "$DOC")"    "文档提交不在候选里"
  assert_contains "$OUT" "blame[anchored]" "使用了内容锚定的 blame 通道"
  assert_contains "$OUT" "grep-msg"       "issue 号命中 message 搜索"
  cd "$ROOT" || exit 1
  mark_done
fi

# ============================================================================
# 场景 2：行漂移 —— 真修复只改几行但整体位移，噪声占据大量行
# ============================================================================
if scenario "line_drift"; then
  REPO=$(new_repo drift)
  cd "$REPO" || exit 1
  {
    echo "#include <stdio.h>"
    echo "#include <string.h>"
    for i in $(seq 0 29); do echo "int h$i(int x) { return x + $i; }"; done
    cat <<'EOF'
int main(void) {
    char buf[8];
    const char *s = getenv("X");
    strcpy(buf, s);
    return 0;
}
EOF
  } > src/app.c
  git add -A >/dev/null; git commit -qm "v1: initial"
  git tag v1.0

  # 噪声：重排 30 个 helper 行
  # 用 awk 而不是 sed -i：BSD sed（macOS）的 -i 把下一个参数当备份后缀，
  # 且替换文本里的 \n 不解释为换行 —— 两处都会在 macOS 上写坏 fixture。
  awk '{ if (match($0, /return x \+ [0-9]+;/)) {
           num = substr($0, RSTART+11, RLENGTH-12)
           sub(/return x \+ [0-9]+;/, "return x + " num " + 100;")
         } print }' src/app.c > src/app.c.new && mv src/app.c.new src/app.c
  git commit -qam "style: reformat helper bodies"

  # 真修复：只插入 1 行守卫
  awk '{ if ($0 == "    strcpy(buf, s);") print "    if (!s) return 1;"
         print }' src/app.c > src/app.c.new && mv src/app.c.new src/app.c
  git commit -qam "fix: guard NULL before strcpy"
  FIX2=$(git rev-parse HEAD)
  git tag v2.0

  OUT=$(bash "$S/collect.sh" "$REPO" v1.0 v2.0 --path src/app.c --range 33,38 \
        --sym strcpy --min-weight 2 2>&1)
  assert_candidate     "$OUT" "$(short_of "$REPO" "$FIX2")"   "行漂移后真修复仍被找到"
  assert_top_candidate "$OUT" "$(short_of "$REPO" "$FIX2")"   "行漂移后真修复排第一"
  assert_not_contains  "$OUT" "blame[range]"                 "没有用错行的 blame[range] 通道"
  assert_contains      "$OUT" "blame[anchored]"              "使用了内容锚定通道"
  cd "$ROOT" || exit 1
  mark_done
fi

# ============================================================================
# 场景 3：跨路径 —— 修复在另一个文件，报错文件一行未动
# ============================================================================
if scenario "cross_path"; then
  REPO=$(new_repo cross)
  cd "$REPO" || exit 1
  cat > src/a.c <<'EOF'
#include <string.h>
int main(void){
  char b[4];
  const char *s = getenv("X");
  strcpy(b,s);
  return 0;
}
EOF
  echo 'int helper(void){ return 1; }' > src/b.c
  git add -A >/dev/null; git commit -qm "v1: initial"
  git tag v1.0

  echo 'int helper(void){ return 2; }' > src/b.c
  git commit -qam "fix: unrelated change in b.c"
  FIX3=$(git rev-parse HEAD)
  git tag v2.0

  OUT=$(bash "$S/collect.sh" "$REPO" v1.0 v2.0 --path src/a.c --range 5,5 \
        --sym getenv --min-weight 1 2>&1)
  assert_candidate "$OUT" "$(short_of "$REPO" "$FIX3")" "修复在别处时也能捞出候选"
  assert_contains   "$OUT" "sibling-path"                   "使用了跨路径扩散通道"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 4：merge —— 修复在分支上开发、merge 进主线
# ============================================================================
if scenario "merge_hidden_fix"; then
  REPO=$(new_repo merge)
  cd "$REPO" || exit 1
  printf 'int helper(void){ return 1; }\n' > src/base.c
  git add -A >/dev/null; git commit -qm "v1: initial"
  git tag v1.0

  git checkout -q -b topic
  printf 'int helper(void){ return 2; }\n' > src/base.c
  git commit -qam "topic: fix the bug"
  TOPIC_FIX=$(git rev-parse HEAD)
  git checkout -q main
  git merge -q --no-ff topic -m "Merge branch 'topic'"
  git tag v2.0

  OUT=$(bash "$S/collect.sh" "$REPO" v1.0 v2.0 --path src/base.c \
        --sym helper --min-weight 3 2>&1)
  assert_candidate   "$OUT" "$(short_of "$REPO" "$TOPIC_FIX")" "pickaxe 穿过 merge 找到分支上的修复"
  assert_contains    "$OUT" "HINT"                           "提示了范围内含 merge commit"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 5：符号抽取 —— greps 与 syms 必须是不同的东西
# ============================================================================
if scenario "symbol_extraction"; then
  cat > /tmp/dr_test_err2.txt <<'EOF'
src/foo.c:10: error: 'FOO_H' undeclared (first use in this function)
See https://github.com/o/r/issues/1234
fatal error: cannot open file 'config.h': No such file or directory
EOF
  SYMS=$("$PY" "$S/extract_symbols.py" /tmp/dr_test_err2.txt --kind syms 2>/dev/null)
  GREPS=$("$PY" "$S/extract_symbols.py" /tmp/dr_test_err2.txt --kind greps 2>/dev/null)

  printf '%s' "$SYMS" | grep -qF "FOO_H" && ok "syms 抽到了报错符号 FOO_H" || bad "syms 没抽到 FOO_H"
  printf '%s' "$GREPS" | grep -qF "#1234" && ok "greps 抽到了 URL 里的 issue 号" || bad "greps 没抽到 #1234"
  printf '%s' "$GREPS" | grep -qF "FOO_H" && bad "greps 不该包含泛符号 FOO_H" || ok "greps 不混入泛符号"
  [ "$SYMS" != "$GREPS" ] && ok "syms 与 greps 输出不同" || bad "syms 与 greps 输出相同"

  # --grepfile 必须能把 issue 号送进 collect 的 message 搜索
  REPO=$(new_repo grepfile)
  cd "$REPO" || exit 1
  printf 'int f(void){return 1;}\n' > src/x.c
  git add -A >/dev/null; git commit -qm "v1: initial"; git tag v1.0
  printf 'int f(void){return 2;}\n' > src/x.c
  git commit -qam "fix: correct the thing (fixes #42)"; git tag v2.0
  # greps 文件里要含该提交 message 里的 issue 号
  printf '#42\n' > /tmp/dr_test_greps2.txt
  OUT=$(bash "$S/collect.sh" "$REPO" v1.0 v2.0 --path src/x.c \
        --grepfile /tmp/dr_test_greps2.txt --min-weight 1 2>&1)
  assert_contains "$OUT" "grep-msg" "--grepfile 触发了 message 搜索"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 6：verify —— 三种方法 + --range 真的生效
# ============================================================================
if scenario "verify_methods"; then
  REPO=$(new_repo verify)
  cd "$REPO" || exit 1
  cat > src/foo.c <<'EOF'
#include <stdio.h>
#include <string.h>
int foo(int x) {
    char buf[16];
    const char *s = getenv("NAME");
    strcpy(buf, s);
    return x + (int)strlen(buf);
}
EOF
  git add -A >/dev/null; git commit -qm "v1: initial"; git tag v1.0
  cat > src/foo.c <<'EOF'
#include <stdio.h>
#include <string.h>
int foo(int x) {
    char buf[16];
    const char *s = getenv("NAME");
    if (s == NULL) { s = ""; }
    strncpy(buf, s, sizeof(buf) - 1);
    buf[sizeof(buf) - 1] = '\0';
    return x + (int)strlen(buf);
}
EOF
  git commit -qam "fix: bound the copy in foo()"; FIXV=$(git rev-parse HEAD); git tag v2.0

  OUT=$(bash "$S/verify.sh" "$REPO" "$FIXV" --A v1.0 --B v2.0 --path src/foo.c \
        --range 5,8 --sym strcpy --sym strncpy \
        --run-cmd 'grep -q "strcpy(buf, s)" src/foo.c' 2>&1)
  assert_contains "$OUT" "A=pass" "方法 A（bisect）通过"
  assert_contains "$OUT" "B=pass" "方法 B（父提交对比）通过"
  assert_contains "$OUT" "C=pass" "方法 C（反向验证）通过"
  assert_contains "$OUT" "first bad commit" "bisect 给出了 first bad commit"
  assert_contains "$OUT" "报错行范围"      "--range 真正参与了验证"

  # 用户的仓库不应被留下任何 worktree
  WT=$(git -C "$REPO" worktree list | wc -l | tr -d ' ')
  [ "$WT" = "1" ] && ok "没有残留临时 worktree" || bad "残留了 worktree（数量 ${WT}）"
  cd "$ROOT" || exit 1
  mark_done
fi

# ============================================================================
# 场景 7：verify --range —— 候选没碰报错区时必须判定为不通过
# ============================================================================
if scenario "verify_range_detects_irrelevance"; then
  REPO=$(new_repo irrelevant)
  cd "$REPO" || exit 1
  printf 'int main(void){\n  int a = 1;\n  int b = 2;\n  return a+b;\n}\n' > src/r.c
  git add -A >/dev/null; git commit -qm "v1: initial"; git tag v1.0
  printf 'int main(void){\n  int a = 1;\n  int b = 2;\n  int c = 3;\n  return a+b+c;\n}\n' > src/r.c
  git commit -qam "chore: add unrelated variable"; FIXR=$(git rev-parse HEAD); git tag v2.0

  OUT=$(bash "$S/verify.sh" "$REPO" "$FIXR" --A v1.0 --B v2.0 --path src/r.c \
        --range 2,3 --sym a --sym b 2>&1)
  assert_contains "$OUT" "内容完全相同" "候选未触及报错区时如实判定为不相关"
  assert_contains "$OUT" "inconclusive"  "未触及报错区时方法 B 判为不确定"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 8：脚本健壮性 —— 坏参数不能静默通过
# ============================================================================
if scenario "robustness"; then
  REPO=$(new_repo robust)
  cd "$REPO" || exit 1
  printf 'int f(void){return 1;}\n' > src/x.c
  git add -A >/dev/null; git commit -qm "v1"; git tag v1.0
  printf 'int f(void){return 2;}\n' > src/x.c
  git commit -qam "chore: tweak"; git tag v2.0

  OUT=$(bash "$S/anchor.sh" "$REPO" v9.9-nonexistent v1.0 2>&1); RC=$?
  [ $RC -ne 0 ] && ok "无效 ref 会报错退出" || bad "无效 ref 没有报错"

  OUT=$(bash "$S/anchor.sh" "$REPO" v1.0 - 2>&1); RC=$?
  [ $RC -eq 0 ] && ok "降级模式（修复版本未知）正常工作" || bad "降级模式退出码 $RC"
  printf '%s' "$OUT" | grep -qF "DEGRADED_MODE=pickaxe-only" \
    && ok "降级模式给出可执行的降级建议" || bad "降级模式没有给出建议"

  OUT=$(bash "$S/collect.sh" "$REPO" v2.0 v2.0 --path src/x.c --min-weight 1 2>&1); RC=$?
  [ $RC -eq 0 ] && ok "空范围（v2.0..v2.0）不报错" || bad "空范围退出码 $RC"

  # 修复不在报错文件里 + 没给 --range 时也不能崩溃
  OUT=$(bash "$S/collect.sh" "$REPO" v1.0 v2.0 --path src/x.c --min-weight 1 2>&1); RC=$?
  [ $RC -eq 0 ] && ok "缺 --range 时不崩溃" || bad "缺 --range 退出码 $RC"

  # 缺 --symfile / --fixed / --grepfile 时也不能崩溃
  OUT=$(bash "$S/collect.sh" "$REPO" v1.0 v2.0 --path src/x.c --min-weight 1 2>&1); RC=$?
  [ $RC -eq 0 ] && ok "同时缺多个可选参数时不崩溃" || bad "缺可选参数退出码 $RC"

  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 9：脚本静态检查
# ============================================================================
if scenario "syntax_and_lint"; then
  for f in "$S"/*.sh; do
    if bash -n "$f" 2>/dev/null; then ok "bash -n $(basename "$f")"; else bad "bash -n $(basename "$f") 有语法错误"; fi
  done
  if [ -z "$PY" ]; then
    info "没找到 python —— 跳过 extract_symbols.py 的编译检查"
  elif "$PY" -m py_compile "$S/extract_symbols.py" 2>/dev/null; then
    ok "extract_symbols.py 编译通过"
    rm -rf "$S/__pycache__"
  else
    bad "extract_symbols.py 编译失败"
  fi
  # set -e 陷阱：管道消费者函数的最后一个命令返回非 0 会杀死脚本
  if grep -qE '^[[:space:]]*record_log\(\)' "$S/collect.sh"; then
    grep -A20 'record_log()' "$S/collect.sh" | grep -q 'return 0' \
      && ok "record_log 有 return 0 保护" || bad "record_log 缺少 return 0（set -e 陷阱）"
  fi
  # 可移植性：BSD sed（macOS）的 -i 把下一个参数当备份后缀，
  # 且替换文本里的 \n 不解释为换行 —— 两处都会在 macOS 上写坏文件。
  # 一律用 awk 重写文件。
  # 匹配真正的命令调用（行首允许空白后是 sed -i），注释与字符串里的不算。
  if grep -rnE '^[[:space:]]*sed[[:space:]]+-i' "$S" "$ROOT/test" 2>/dev/null; then
    bad "存在 sed -i（BSD sed 在 macOS 上语义不同）"
  else
    ok "没有 sed -i（跨平台安全）"
  fi
  # 判据命令不能经 bash -c 传给 git bisect run —— git 内部会用 /bin/sh -c 拼接，
  # 嵌套引号在各平台 sh 里解析规则不同。改为写脚本文件。
  if grep -n 'bisect run bash -c' "$S/verify.sh" | grep -vE ':[[:space:]]*#'; then
    bad "verify.sh 仍用 bisect run bash -c（引号嵌套跨平台不安全）"
  else
    ok "bisect 判据不走 bash -c（跨平台安全）"
  fi
  # bash 3.2（macOS 系统自带）在 set -u 下，会把变量名后面紧跟的多字节字符的
  # 首字节当作变量名的一部分 —— "$RC）" 会被当成未绑定的 "RC<乱码>" 而报错。
  # 变量与多字节文本相邻时一律写成 ${VAR} 显式定界。
  MBAD=$("$PY" - "$S" "$ROOT/test" <<'PYEOF' 2>/dev/null || true
import re, sys, glob, os
if not sys.argv[1:]:
    sys.exit(0)
pat = re.compile(r'\$([A-Za-z_][A-Za-z0-9_]*)')
hits = []
for root in sys.argv[1:]:
    for f in glob.glob(os.path.join(root, '*.sh')):
        try:
            lines = open(f, encoding='utf-8').read().split('\n')
        except Exception:
            continue
        for i, line in enumerate(lines, 1):
            if line.lstrip().startswith('#'):
                continue
            for m in pat.finditer(line):
                e = m.end()
                if e < len(line) and ord(line[e]) > 127:
                    hits.append(f"{f}:{i}")
print(' '.join(hits))
PYEOF
)
  if [ -z "$PY" ]; then
    info "没找到 python —— 跳过「变量引用定界」检查"
  elif [ -n "${MBAD}" ]; then
    bad "变量后紧跟多字节字符（bash 3.2 会误判变量名）: ${MBAD}"
  else
    ok "变量引用都做了显式定界（bash 3.2 安全）"
  fi
mark_done
fi

# ============================================================================
# 场景 10：SKILL.md 与脚本接口一致性
# ============================================================================
if scenario "doc_script_consistency"; then
  SKILLMD="$ROOT/SKILL.md"
  for s in acquire.sh anchor.sh collect.sh inspect.sh verify.sh extract_symbols.py; do
    if [ -f "$S/$s" ]; then ok "脚本存在：$s"; else bad "脚本缺失：$s"; fi
  done
  grep -qF 'defect-resolution' "$SKILLMD" && ok "SKILL.md 存在且提到 skill 名" || bad "SKILL.md 缺失"
  grep -qE '^name:[[:space:]]*defect-resolution' "$SKILLMD" && ok "SKILL.md frontmatter name 正确" || bad "SKILL.md frontmatter name 缺失"
  grep -qE '^description:' "$SKILLMD" && ok "SKILL.md 有 description" || bad "SKILL.md 缺 description"
  # SKILL.md 里提到的每个脚本都必须真实存在
  # 只检查"本 skill 自己的脚本"—— SKILL.md 里也会提到 setup.py/Makefile 这类
  # 用户项目里的构建文件名，它们不是本仓库的文件
  for s in acquire.sh anchor.sh collect.sh inspect.sh verify.sh extract_symbols.py; do
    grep -qF "$s" "$SKILLMD" && ok "SKILL.md 记录了脚本：$s" || bad "SKILL.md 没记录脚本：$s"
    [ -f "$S/$s" ] || bad "脚本缺失：$s"
  done
  # lib.sh 是脚本间的共用库，由脚本自己 source，不面向用户直接调用
  [ -f "$S/lib.sh" ] && ok "共用库 lib.sh 存在" || bad "共用库 lib.sh 缺失"
  ok "SKILL.md 引用的脚本全部存在"
  # 权重对照表里的通道名要真实存在于 collect.sh
  for ch in "blame\[anchored\]" "blame\[removed\]" "sibling-path" "grep-msg"; do
    grep -q "$ch" "$S/collect.sh" && ok "通道存在：$ch" || bad "通道缺失：$ch"
  done

  # 文档里列的脚本必须都真实存在（反向也查一遍：脚本存在但文档没提）
  for s in acquire.sh anchor.sh collect.sh inspect.sh verify.sh \
           version_bisect.sh extract_symbols.py report.sh; do
    grep -qF "$s" "$SKILLMD" && ok "SKILL.md 记录了脚本：$s" || bad "SKILL.md 没记录脚本：$s"
    [ -f "$S/$s" ] || bad "脚本缺失：$s"
  done
  # 反向：scripts/ 下每个用户可见的脚本都要在 SKILL.md 里有出处
  for s in acquire.sh anchor.sh collect.sh inspect.sh verify.sh \
           version_bisect.sh extract_symbols.py report.sh; do
    [ -f "$S/$s" ] || continue
    grep -qF "$s" "$SKILLMD" || bad "脚本存在但 SKILL.md 没提：$s"
  done
  ok "SKILL.md 引用的脚本全部存在"

  # README 里声称的脚本数量必须与实际一致
  NSH=0
  for s in "$S"/*.sh "$S"/*.py; do
    [ -f "$s" ] || continue
    case "$(basename "$s")" in lib.sh) continue ;; esac
    NSH=$((NSH+1))
  done
  RSH=$(grep -oE '[0-9]+ 个取证脚本' "$ROOT/README.md" | head -1 | grep -oE '^[0-9]+')
  if [ -n "$RSH" ]; then
    [ "$RSH" = "$NSH" ] && ok "README 声称的脚本数量与实际一致（${NSH}）" \
                        || bad "README 说 ${RSH} 个脚本，实际 ${NSH} 个"
  else
    bad "README 里找不到脚本数量的声明"
  fi

  # 测试数量由 test/assertion-count.txt 在套件末尾统一校验（不依赖 CHANGELOG 散文）；
  # 注意这个检查**不能**放在场景中间 —— $PASS 是运行中的计数器，在场景中间它只
  # 统计到"到目前为止"的断言数。

  # VERSION_TABLE 的取值必须与实现一致（BAD/GOOD/UNKNOWN，不是 broken/fixed）
  if grep -qE 'VERSION_TABLE=.*=broken|VERSION_TABLE=.*=fixed' "$SKILLMD"; then
    bad "SKILL.md 里的 VERSION_TABLE 示例用了旧的 broken/fixed 取值"
  else
    ok "SKILL.md 的 VERSION_TABLE 示例用的是 BAD/GOOD/UNKNOWN"
  fi

  # 判据三态约定必须在 SKILL.md、verification.md、SECURITY.md 里都写清楚
  for f in "$SKILLMD" "$ROOT/references/verification.md" "$ROOT/SECURITY.md"; do
    grep -q 'UNKNOWN' "$f" && ok "三态约定已记录：$(basename "$f")" \
                          || bad "三态约定未记录：$(basename "$f")"
  done
mark_done
fi

# ============================================================================
# 场景 11：版本归属（主场景核心）—— 修复版本必须算对
# ============================================================================
if scenario "version_attribution"; then
  REPO=$(new_repo versions)
  cd "$REPO" || exit 1
  printf 'int f(void){return 1;}\n' > src/a.c
  git add -A >/dev/null; git commit -qm "v1.0.0: initial"; git tag v1.0.0
  printf 'int f(void){return 2;}\n' > src/a.c
  git commit -qam "the fix"; MIDFIX=$(git rev-parse HEAD)
  printf 'int f(void){return 3;}\n' > src/a.c
  git commit -qam "later work"; git tag v2.0.0

  # 关键断言：git describe 会给 v1.0.0（错的，仍带 bug），版本归属必须给 v2.0.0
  DESC=$(git describe --tags --abbrev=0 "$MIDFIX")
  [ "$DESC" = "v1.0.0" ] && info "（前提确认：git describe 确实给的是错误的 v1.0.0）" \
                          || info "（前提：git describe 给的是 ${DESC}）"

  OUT=$(bash "$S/inspect.sh" "$REPO" "$MIDFIX" --path src/a.c 2>&1)
  assert_contains "$OUT" "首次包含该修复的发布版本: v2.0.0" "首次包含修复的发布版本算对了"
  assert_contains "$OUT" "上一个发布版本（仍含此缺陷）: v1.0.0" "上一个仍含缺陷的版本算对了"
  assert_not_contains "$OUT" "首次包含该修复的发布版本: v1.0.0" "没有误用 git describe 的结果"

  # 候选表必须带"修复版本"列
  OUT=$(bash "$S/collect.sh" "$REPO" v1.0.0 v2.0.0 --path src/a.c --sym f --min-weight 2 2>&1)
  assert_contains "$OUT" "修复版本" "候选表包含修复版本列"
  assert_contains "$OUT" "v2.0.0"        "候选表给出了正确的修复版本"

  # verify 头部也要打印版本归属
  OUT=$(bash "$S/verify.sh" "$REPO" "$MIDFIX" --A v1.0.0 --B v2.0.0 --path src/a.c --sym f 2>&1)
  assert_contains "$OUT" "修复版本" "verify 头部打印修复版本"

  # anchor 要输出区间内的版本序列
  OUT=$(bash "$S/anchor.sh" "$REPO" v1.0.0 v2.0.0 --path src/a.c 2>&1)
  assert_contains "$OUT" "TAG_SEQUENCE=" "anchor 输出版本序列"
  assert_contains "$OUT" "v1.0.0" "版本序列包含起始版本"
  assert_contains "$OUT" "v2.0.0" "版本序列包含结束版本"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 12：私有/本地仓库 —— 零网络，非 git 目录的明确诊断
# ============================================================================
if scenario "private_and_offline"; then
  REPO=$(new_repo private)
  cd "$REPO" || exit 1
  printf 'int f(void){return 1;}\n' > src/a.c
  git add -A >/dev/null; git commit -qm "v1"; git tag v1.0
  printf 'int f(void){return 2;}\n' > src/a.c
  git commit -qam "fix"; git tag v2.0

  # acquire 本地仓库应报告不使用网络
  OUT=$(bash "$S/acquire.sh" "$REPO" 2>&1)
  assert_contains "$OUT" "SOURCE=local"  "本地仓库被正确识别"
  assert_contains "$OUT" "NETWORK=not-used" "本地仓库不联网"

  # --offline 模式
  OUT=$(bash "$S/acquire.sh" "$REPO" v1.0 --offline 2>&1)
  assert_contains "$OUT" "已关闭 git 网络协议与代理" "--offline 明确声明关闭 git 网络"
  assert_contains "$OUT" "不是操作系统级网络隔离" "--offline 不夸大安全承诺"

  # 非 git 目录要给出可操作的诊断，而不是笼统报错
  NOGIT="$WORKROOT/notgit"; mkdir -p "$NOGIT/src"; printf 'int f(void){return 1;}\n' > "$NOGIT/src/a.c"
  OUT=$(bash "$S/acquire.sh" "$NOGIT" 2>&1); RC=$?
  [ $RC -ne 0 ] && ok "非 git 目录报错退出" || bad "非 git 目录没有报错"
  assert_contains "$OUT" "不是 git 仓库"      "非 git 目录给出明确原因"
  assert_contains "$OUT" "可行出路"          "非 git 目录给出可行出路"
  assert_contains "$OUT" "开源项目"          "诊断里提到可改用上游开源仓库"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 13：版本序列 —— 修复可能落在中间版本
# ============================================================================
if scenario "intermediate_release"; then
  REPO=$(new_repo inter)
  cd "$REPO" || exit 1
  printf 'int f(void){return 1;}\n' > src/a.c
  git add -A >/dev/null; git commit -qm "v1"; git tag v1.0.0
  printf 'int f(void){return 2;}\n' > src/a.c
  git commit -qam "fix in middle release"; MIDFIX=$(git rev-parse HEAD); git tag v1.1.0
  printf 'int f(void){return 3;}\n' > src/a.c
  git commit -qam "later"; git tag v2.0.0

  # 用户视角：v1.0.0 有 bug，v2.0.0 好了 → 修复其实在 v1.1.0
  # 版本维度判定（主场景能力）
  # 判据必须用**坏版本里存在**的文本（报错现场那行）
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0.0 v2.0.0 --path src/a.c \
        --contains 'return 1;' 2>&1)
  assert_contains "$OUT" "FIX_VERSION=v1.1.0"        "版本维度定位到中间版本 v1.1.0"
  assert_contains "$OUT" "STILL_BROKEN_BEFORE=v1.0.0" "上一个仍含缺陷的版本算对了"
  assert_contains "$OUT" "TAG_SEQUENCE="             "输出了版本序列"

  # 提交维度：真实修复仍应被找到
  OUT=$(bash "$S/collect.sh" "$REPO" v1.0.0 v1.1.0 --path src/a.c --sym f --min-weight 2 2>&1)
  assert_candidate     "$OUT" "$(short_of "$REPO" "$MIDFIX")" "收窄区间后真修复在候选里"
  assert_top_candidate "$OUT" "$(short_of "$REPO" "$MIDFIX")" "收窄区间后真修复排第一"

  # 版本归属确认
  OUT=$(bash "$S/inspect.sh" "$REPO" "$MIDFIX" --path src/a.c 2>&1)
  assert_contains "$OUT" "首次包含该修复的发布版本: v1.1.0" "正确识别出修复在中间版本 v1.1.0"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 14：version_bisect.sh 的三种判据
# ============================================================================
if scenario "version_bisect_criteria"; then
  REPO=$(new_repo vbc)
  cd "$REPO" || exit 1
  printf '#include <string.h>\nint f(void){\n  char b[4];\n  const char *s = getenv("X");\n  strcpy(b,s);\n  return 0;\n}\n' > src/a.c
  git add -A >/dev/null; git commit -qm "v1"; git tag v1.0.0
  printf '#include <string.h>\nint f(void){\n  char b[4];\n  const char *s = getenv("X");\n  strcpy(b,s);\n  return 0;\n}\n// noise\n' > src/a.c
  git commit -qam "noise"; git tag v1.1.0
  printf '#include <string.h>\nint f(void){\n  char b[4];\n  const char *s = getenv("X");\n  if(!s) return 1;\n  strncpy(b,s,3);\n  return 0;\n}\n' > src/a.c
  git commit -qam "fix"; git tag v1.2.0

  # --contains：报错现场文本消失 = 已修复
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0.0 v1.2.0 --path src/a.c --contains 'strcpy(b,s)' 2>&1)
  assert_contains "$OUT" "FIX_VERSION=v1.2.0" "--contains 判据定位正确"

  # --sym：符号消失 = 已修复
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0.0 v1.2.0 --path src/a.c --sym 'strcpy(b,s)' 2>&1)
  assert_contains "$OUT" "FIX_VERSION=v1.2.0" "--sym 判据定位正确"

  # --missing：修复版才有的内容出现 = 已修复
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0.0 v1.2.0 --path src/a.c --missing 'if(!s)' 2>&1)
  assert_contains "$OUT" "FIX_VERSION=v1.2.0" "--missing 判据定位正确"

  # --missing 的内容在坏版本就存在时，应被忽略并警告
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0.0 v1.2.0 --path src/a.c --missing 'strcpy' 2>&1)
  assert_contains "$OUT" "在坏版本中就存在" "--missing 忽略了无效判据"

  # --run-cmd：与 bisect 同约定（0 = 仍有 bug）
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0.0 v1.2.0 --path src/a.c \
        --run-cmd 'grep -q "strcpy(b,s)" src/a.c' 2>&1)
  assert_contains "$OUT" "FIX_VERSION=v1.2.0" "--run-cmd 判据定位正确"

  # --tag-list：只列版本不做判定
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0.0 v1.2.0 --tag-list 2>&1)
  assert_contains "$OUT" "v1.0.0" "--tag-list 列出版本"
  assert_contains "$OUT" "v1.2.0" "--tag-list 列出版本"
  assert_not_contains "$OUT" "FIX_VERSION=" "--tag-list 不做判定"
  cd "$ROOT" || exit 1
  mark_done
fi

# ============================================================================
# 场景 15：判据校验的兜底 —— 全无效判据必须报错，不能输出错误结论
# ============================================================================
if scenario "invalid_criteria_hard_fail"; then
  REPO=$(new_repo invc)
  cd "$REPO" || exit 1
  printf 'int f(void){return 1;}\n' > src/a.c
  git add -A >/dev/null; git commit -qm v1 >/dev/null; git tag v1.0.0
  printf 'int f(void){return 2;}\n' > src/a.c; git commit -qam fix >/dev/null; git tag v2.0.0

  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0.0 v2.0.0 --path src/a.c --sym '不存在的符号XYZ' 2>&1)
  RC=$?
  # 用 ${RC} 显式定界：bash 3.2（macOS）在 set -u 下会把变量名后面紧跟的
  # 多字节字符首字节当作变量名的一部分，$RC） 会被解析成未绑定的 RC+乱码。
  if [ "${RC}" -ne 0 ]; then
    ok "全无效判据报错退出（rc=${RC}）"
  else
    bad "全无效判据静默通过"
  fi
  assert_not_contains "$OUT" "FIX_VERSION=" "不输出错误的 FIX_VERSION"
  assert_contains "$OUT" "全部无效" "给出判据无效的原因"

  # --contains 给了修复后才有的内容 → 无效 → 报错
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0.0 v2.0.0 --path src/a.c --contains 'return 2;' 2>&1)
  RC=$?
  if [ "${RC}" -ne 0 ]; then
    ok "--contains 反向判据也报错退出"
  else
    bad "--contains 反向判据静默通过"
  fi
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 16：自动判据 —— 修复改文件中部时不能误判（内容对比而非行存在性）
# ============================================================================
if scenario "auto_criterion_midfile_fix"; then
  REPO=$(new_repo autoc)
  cd "$REPO" || exit 1
  mkdir -p src
  { echo "#include <stdio.h>"; echo "int f(void) {"; echo "    return 1;"; echo "}"; } > src/a.c
  git add -A >/dev/null; git commit -qm v1 >/dev/null; git tag v1.0.0
  { echo "#include <stdio.h>"; echo "int f(void) {"; echo "    return 2;"; echo "}"; } > src/a.c
  git commit -qam fix >/dev/null; git tag v2.0.0

  # 自动判据只能报告代码片段变化，不能把“内容变了”当成“缺陷修好了”。
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0.0 v2.0.0 --path src/a.c 2>&1)
  assert_contains "$OUT" "ATTRIBUTION_STATUS=HEURISTIC_ONLY" "仅自动判据时归因状态为 HEURISTIC_ONLY"
  assert_contains "$OUT" "AUTO_CRITERION=HEURISTIC_ONLY" "输出 AUTO_CRITERION=HEURISTIC_ONLY"
  assert_contains "$OUT" "v1.0.0=UNKNOWN,v2.0.0=UNKNOWN" "自动判据下逐版本状态保持 UNKNOWN"
  assert_contains "$OUT" "AUTO_TABLE=v1.0.0=UNCHANGED,v2.0.0=CHANGED," "自动比较区分 UNCHANGED 与 CHANGED"
  assert_contains "$OUT" "AUTO_EARLIEST_CHANGED=v2.0.0" "自动比较给出最早变化版本作为线索"
  if printf '%s\n' "$OUT" | grep -qx 'FIX_VERSION='; then
    ok "自动判据不输出 FIX_VERSION"
  else
    bad "自动判据输出了 FIX_VERSION（把代码变化当成缺陷修复）"
  fi
  assert_not_contains "$OUT" "FIX_VERSION=v2.0.0" "自动判据没有伪造确定修复版本"

  # 显式判据仍然能定位到真正修复版本
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0.0 v2.0.0 --path src/a.c \
        --contains 'return 1;' 2>&1)
  assert_contains "$OUT" "FIX_VERSION=v2.0.0" "显式 --contains 判据仍能定位修复版本"
  assert_contains "$OUT" "STILL_BROKEN_BEFORE=v1.0.0" "显式判据的上一个缺陷版本算对"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 17：annotated tag 的版本归属 + 日期用 tag creatordate
# ============================================================================
if scenario "annotated_tag_attribution"; then
  REPO=$(new_repo anno)
  cd "$REPO" || exit 1
  mkdir -p src
  printf 'int f(void){return 1;}\n' > src/a.c
  git add -A >/dev/null; git commit -qm v1 >/dev/null
  git tag -a v1.0.0 -m "release v1"
  printf 'int f(void){return 2;}\n' > src/a.c
  GIT_AUTHOR_DATE="2020-01-01T00:00:00" git commit -qam "fix (old author date)" >/dev/null
  git tag -a v2.0.0 -m "release v2"
  FIX=$(git rev-parse HEAD)

  OUT=$(bash "$S/inspect.sh" "$REPO" "$FIX" --path src/a.c 2>&1)
  assert_contains "$OUT" "首次包含该修复的发布版本: v2.0.0" "annotated tag 归属正确"
  # author date 是 2020-01-01，若误用它当 tag 日期就会输出 2020
  printf '%s' "$OUT" | grep "首次包含该修复" | grep -q "2020" \
    && bad "日期误用了 commit 的 author date（2020）" \
    || ok "日期来自 tag 的 creatordate"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 18：anchor 版本序列不混入问题版本之前的 tag
# ============================================================================
if scenario "anchor_sequence_scoped"; then
  REPO=$(new_repo seqscope)
  cd "$REPO" || exit 1
  mkdir -p src
  printf 'int f(void){return 0;}\n' > src/a.c
  git add -A >/dev/null; git commit -qm pre >/dev/null; git tag v0.9.0
  printf 'int f(void){return 1;}\n' > src/a.c
  git commit -qam v1 >/dev/null; git tag v1.0.0
  printf 'int f(void){return 2;}\n' > src/a.c
  git commit -qam fix >/dev/null; git tag v1.1.0
  printf 'int f(void){return 3;}\n' > src/a.c
  git commit -qam later >/dev/null; git tag v2.0.0

  OUT=$(bash "$S/anchor.sh" "$REPO" v1.0.0 v2.0.0 --path src/a.c 2>&1)
  assert_contains "$OUT" "TAG_SEQUENCE=v1.0.0 v1.1.0 v2.0.0" "版本序列从问题版本开始"
  assert_not_contains "$OUT" "v0.9.0" "问题版本之前的 tag 不混入序列"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 19：多分支版本归属 —— 不能跨分支选 previous_tag
#
# 这是本次整改的核心场景。旧实现用
#   git tag --no-contains <sha> --sort=-creatordate | head -1
# 找"上一个版本"，会把**其它分支**上的 tag 当成当前发布线的上一个版本 ——
# stable-1.0 分支上的修复会得到 v2.0.0 这种主线版本作为升级建议。
#
# 关键：tag 的 creatordate 故意设置为**不符合拓扑顺序** ——
# stable 分支的 tag 打得更晚但版本号更小、拓扑上更早。
# ============================================================================
if scenario "multi_branch_attribution"; then
  REPO=$(new_repo branches)
  cd "$REPO" || exit 1
  printf 'int f(void){return 1;}\n' > src/a.c
  git add -A >/dev/null; git commit -qm "v1.0.0: initial" >/dev/null; git tag v1.0.0

  # 从 v1.0.0 分出 stable-1.0 维护分支
  git checkout -q -b stable-1.0
  printf 'int f(void){return 5;}\n' > src/a.c
  git commit -qam "stable: fix on maintenance branch" >/dev/null
  STABLE_FIX=$(git rev-parse HEAD)
  # 故意让 stable 的 tag **晚**打（creatordate 更晚），但它拓扑上更早
  git tag -a v1.0.1 -m "stable release"

  # 主线上的独立修复
  git checkout -q main
  printf 'int f(void){return 2;}\n' > src/a.c
  git commit -qam "main: fix on mainline" >/dev/null
  MAIN_FIX=$(git rev-parse HEAD)
  git tag v2.0.0

  # 前提确认：旧算法确实会跨分支取错
  OLD_PREV=$(git tag --no-contains "$STABLE_FIX" --sort=-creatordate | head -1)
  if [ "$OLD_PREV" = "v2.0.0" ]; then
    info "（前提确认：旧算法对 stable 修复给出的 previous_tag 是 v2.0.0 —— 跨分支错误）"
  else
    info "（前提：旧算法给出 ${OLD_PREV}）"
  fi

  # stable 分支上的修复：previous_tag 必须是同线的 v1.0.0，**不能**是 v2.0.0
  OUT=$(bash "$S/inspect.sh" "$REPO" "$STABLE_FIX" --path src/a.c 2>&1)
  assert_contains "$OUT" "首次包含该修复的发布版本: v1.0.1" "stable 修复归属到 v1.0.1"
  assert_contains "$OUT" "上一个发布版本（仍含此缺陷）: v1.0.0" "stable 修复的上个版本是同线的 v1.0.0"
  assert_not_contains "$OUT" "上一个发布版本（仍含此缺陷）: v2.0.0" "没有跨分支把主线版本当成 stable 的上个版本"

  # 主线上的修复：归属到 v2.0.0，上个版本 v1.0.0
  OUT=$(bash "$S/inspect.sh" "$REPO" "$MAIN_FIX" --path src/a.c 2>&1)
  assert_contains "$OUT" "首次包含该修复的发布版本: v2.0.0" "main 修复归属到 v2.0.0"
  assert_contains "$OUT" "上一个发布版本（仍含此缺陷）: v1.0.0" "main 修复的上个版本算对"

  # verify.sh 也要给出一致的版本归属
  OUT=$(bash "$S/verify.sh" "$REPO" "$STABLE_FIX" --A v1.0.0 --B v1.0.1 --path src/a.c 2>&1)
  assert_contains "$OUT" "修复版本   v1.0.1" "verify 头部给出正确的修复版本"
  assert_contains "$OUT" "上个版本   v1.0.0" "verify 头部给出同线的上个版本"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 20：版本归属不能只看时间戳 —— 必须按拓扑
#
# 构造：两个 tag 的 creatordate 与拓扑顺序**相反**。
# 旧实现按 creatordate 排序会把顺序搞反。
# ============================================================================
if scenario "attribution_topology_not_time"; then
  REPO=$(new_repo topo)
  cd "$REPO" || exit 1
  printf 'int f(void){return 1;}\n' > src/a.c
  git add -A >/dev/null; git commit -qm "initial" >/dev/null
  # v1.0.0 的 tag 故意打得很晚
  GIT_COMMITTER_DATE="2030-01-01T00:00:00" git tag -a v1.0.0 -m "old version, late tag"
  printf 'int f(void){return 2;}\n' > src/a.c
  git commit -qam "fix" >/dev/null
  FIXC=$(git rev-parse HEAD)
  # v2.0.0 的 tag 故意打得很早
  GIT_COMMITTER_DATE="2000-01-01T00:00:00" git tag -a v2.0.0 -m "new version, early tag"

  # 拓扑上 v1.0.0 在前、v2.0.0 在后；时间戳上正好相反
  OUT=$(bash "$S/inspect.sh" "$REPO" "$FIXC" --path src/a.c 2>&1)
  assert_contains "$OUT" "首次包含该修复的发布版本: v2.0.0" "按拓扑而非时间戳判定修复版本"
  assert_contains "$OUT" "上一个发布版本（仍含此缺陷）: v1.0.0" "按拓扑而非时间戳判定上个版本"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 21：多路径判定 —— 不能在第一个文件就提前返回
#
# 旧实现：for 循环里遇到第一个不含缺陷特征的文件就 return 1（已修复），
# 导致后续文件根本没检查 —— src/a.c 干净就会把仍有缺陷的版本误判成已修复。
# ============================================================================
if scenario "multi_path_judgement"; then
  REPO=$(new_repo multipath)
  cd "$REPO" || exit 1
  printf 'int a(void){return 1;}\n' > src/a.c
  printf 'int b(void){ return BUG_CODE; }\n' > src/b.c
  git add -A >/dev/null; git commit -qm "v1" >/dev/null; git tag v1.0
  # 只改了 a.c，b.c 的缺陷还在
  printf 'int a(void){return 2;}\n' > src/a.c
  git commit -qam "partial fix (b.c still broken)" >/dev/null; git tag v1.1
  # 两个文件都修了
  printf 'int a(void){return 3;}\n' > src/a.c
  printf 'int b(void){ return FIXED_CODE; }\n' > src/b.c
  git commit -qam "full fix" >/dev/null; git tag v1.2

  # v1.1 时 a.c 已干净、b.c 仍有缺陷 → 必须判 BAD
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0 v1.1 --path src/a.c --path src/b.c \
        --contains "BUG_CODE" 2>&1)
  assert_contains "$OUT" "v1.1=VERIFIED_BAD" "多路径：b.c 仍有缺陷时判 BAD（没有提前 return）"
  assert_not_contains "$OUT" "FIX_VERSION=v1.1" "多路径：没有把 v1.1 误判成已修复"

  # 全范围：真正的转变点在 v1.2
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0 v1.2 --path src/a.c --path src/b.c \
        --contains "BUG_CODE" 2>&1)
  assert_contains "$OUT" "FIX_VERSION=v1.2" "多路径：找到真正的修复版本 v1.2"
  assert_contains "$OUT" "STILL_BROKEN_BEFORE=v1.1" "多路径：上个含缺陷版本算对"

  # 单路径（只有 b.c）也必须判 BAD
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0 v1.1 --path src/b.c --contains "BUG_CODE" 2>&1)
  assert_contains "$OUT" "v1.1=VERIFIED_BAD" "单路径：缺陷仍在时判 BAD"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 22：文件被删除/重命名 → UNKNOWN，不是"已修复"
# ============================================================================
if scenario "unreadable_path_is_unknown"; then
  REPO=$(new_repo renamed)
  cd "$REPO" || exit 1
  printf 'int f(void){ BUG_CODE; }\n' > src/a.c
  git add -A >/dev/null; git commit -qm "v1" >/dev/null; git tag v1.0
  git mv src/a.c src/b.c
  git commit -qm "rename a.c -> b.c" >/dev/null; git tag v1.1

  # 在 v1.1 上，src/a.c 已不存在（被重命名）→ UNKNOWN，不能是 GOOD
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0 v1.1 --path src/a.c --contains "BUG_CODE" 2>&1)
  assert_contains "$OUT" "v1.1=UNKNOWN" "文件被重命名 → 判 UNKNOWN 而不是已修复"
  assert_not_contains "$OUT" "FIX_VERSION=v1.1" "文件不可读时没有给出伪造的 FIX_VERSION"
  assert_contains "$OUT" "UNKNOWN" "给出了 UNKNOWN 的说明"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 23：run-cmd 三态 —— 构建失败不能当成"修好了"
#
# 旧实现：任意非零退出码都算 GOOD。
# `make` 因为缺编译器而失败 → 被误判成"这个版本修好了 bug"。
# ============================================================================
if scenario "run_cmd_tristate"; then
  REPO=$(new_repo tristate)
  cd "$REPO" || exit 1
  printf 'int f(void){ BUG_MARKER; }\n' > src/a.c
  git add -A >/dev/null; git commit -qm "v1" >/dev/null; git tag v1.0
  printf 'int f(void){ BUG_MARKER; }\n' > src/a.c
  git commit -qam "noise" >/dev/null; git tag v1.1
  printf 'int f(void){ FIXED_MARKER; }\n' > src/a.c
  git commit -qam "fix" >/dev/null; git tag v1.2

  # 0 = BAD（缺陷仍在）
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0 v1.2 --run-cmd 'grep -q BUG_MARKER src/a.c' 2>&1)
  assert_contains "$OUT" "v1.0=VERIFIED_BAD" "run-cmd 返回 0 → BAD"
  assert_contains "$OUT" "v1.2=VERIFIED_GOOD" "run-cmd 缺陷消失 → GOOD"
  assert_contains "$OUT" "FIX_VERSION=v1.2" "run-cmd 正常路径定位正确"

  # 1 = GOOD（缺陷已消失）
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0 v1.2 --run-cmd 'grep -q FIXED_MARKER src/a.c' 2>&1)
  assert_contains "$OUT" "v1.0=VERIFIED_GOOD" "run-cmd 返回 1 → GOOD"

  # 125 = UNKNOWN（显式跳过）
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0 v1.2 --run-cmd 'exit 125' 2>&1)
  assert_contains "$OUT" "v1.0=UNKNOWN" "run-cmd 返回 125 → UNKNOWN"
  assert_not_contains "$OUT" "=VERIFIED_GOOD" "run-cmd 返回 125 没有被当成 GOOD"

  # 其它非 0 退出码 = UNKNOWN（构建失败的典型情形）
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0 v1.2 --run-cmd 'exit 127' 2>&1)
  assert_contains "$OUT" "v1.0=UNKNOWN" "run-cmd 返回 127（命令找不到）→ UNKNOWN"
  # 判定表里不能出现 GOOD —— 注意不能直接断言输出里没有 "GOOD" 这个词：
  # 说明文字里也会提到 "1=GOOD(缺陷已消失)"。要看的是**判定结果**。
  VT=$(printf '%s' "$OUT" | grep -A1 '^VERSION_TABLE=' | tail -1)
  if printf '%s' "$VT" | grep -q 'VERIFIED_GOOD'; then
    bad "run-cmd 返回 127 时判定表里出现了 GOOD：${VT}"
  else
    ok "run-cmd 返回 127 没有被当成 GOOD"
  fi

  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0 v1.2 --run-cmd 'exit 2' 2>&1)
  assert_contains "$OUT" "v1.0=UNKNOWN" "run-cmd 返回 2（构建失败）→ UNKNOWN"
  VT=$(printf '%s' "$OUT" | grep -A1 '^VERSION_TABLE=' | tail -1)
  if printf '%s' "$VT" | grep -q 'VERIFIED_GOOD'; then
    bad "run-cmd 返回 2 时判定表里出现了 GOOD：${VT}"
  else
    ok "run-cmd 返回 2 没有被当成 GOOD"
  fi
  assert_contains "$OUT" "UNKNOWN **不等于** 已修复" "明确说明 UNKNOWN 不等于已修复"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 24：run-cmd 每个 tag 只执行一次
#
# 旧实现：判定跑两遍（算 FIX_VERSION 一遍、生成 VERSION_TABLE 一遍），
# --run-cmd 会把用户的构建命令重复执行 —— 大仓库上这是巨大的时间浪费。
# 用一个计数文件记录每个 tag 的命令调用次数。
# ============================================================================
if scenario "run_cmd_not_repeated"; then
  REPO=$(new_repo once)
  cd "$REPO" || exit 1
  printf 'int f(void){ BUG; }\n' > src/a.c
  git add -A >/dev/null; git commit -qm "v1" >/dev/null; git tag v1.0
  # 每个噪声提交都要真的改文件 —— 否则 git 不产生新提交，
  # 两个 tag 会指向同一个 commit，判据命令里的 `git describe` 就分不出是哪个 tag。
  printf 'int f(void){ BUG; int n1; }\n' > src/a.c
  git commit -qam "n1" >/dev/null; git tag v1.1
  printf 'int f(void){ BUG; int n2; }\n' > src/a.c
  git commit -qam "n2" >/dev/null; git tag v1.2
  printf 'int f(void){ OK; }\n' > src/a.c
  git commit -qam "fix" >/dev/null; git tag v1.3

  COUNTER="$WORKROOT/cmd_counter.txt"
  : > "$COUNTER"
  # 判据命令把当前 tag 记进计数文件 —— 每个 tag 应该只出现一次。
  # 用 git describe --exact-match 拿当前 tag（detached HEAD 也能拿到）。
  RUNCMD="echo \"\$(git describe --tags --exact-match 2>/dev/null || echo NOTAG)\" >> '$COUNTER'; grep -q BUG src/a.c"
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0 v1.3 --run-cmd "$RUNCMD" 2>&1)
  assert_contains "$OUT" "FIX_VERSION=v1.3" "单次执行的判据仍能定位到修复版本"

  if [ -f "$COUNTER" ]; then
    DUP=$(sort "$COUNTER" | uniq -d | head -5)
    TOTAL_CALLS=$(grep -c '' "$COUNTER")
    if [ -z "$DUP" ]; then
      ok "每个 tag 的判据命令只执行了一次（共 ${TOTAL_CALLS} 次调用）"
    else
      bad "判据命令被重复执行：$(printf '%s' "$DUP" | tr '\n' ' ')"
    fi
    # 3 个 BAD 版本 + 1 个 GOOD 版本 = 4 次调用（找到 GOOD 就停）
    if [ "$TOTAL_CALLS" -le 4 ]; then
      ok "判据命令调用次数在预期范围内（${TOTAL_CALLS} ≤ 4）"
    else
      bad "判据命令调用次数过多：${TOTAL_CALLS}（预期 ≤ 4）"
    fi
  else
    bad "判据命令没有留下计数记录"
  fi
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 25：verify.sh --keep —— 真的保留 worktree
#
# 旧实现：cleanup() 先 `worktree remove` 再检查 KEEP，
# 结果打印"已保留"但目录其实已经没了 —— 用户照着提示去调试会扑空。
# ============================================================================
if scenario "verify_keep_preserves_worktree"; then
  REPO=$(new_repo keep)
  cd "$REPO" || exit 1
  printf 'int f(void){\n  strcpy(b,s);\n}\n' > src/a.c
  git add -A >/dev/null; git commit -qm "v1" >/dev/null; git tag v1.0
  printf 'int f(void){\n  int x=1;\n  strcpy(b,s);\n}\n' > src/a.c
  git commit -qam "noise" >/dev/null
  printf 'int f(void){\n  int x=1;\n  if(!s) return 1;\n  strcpy(b,s);\n}\n' > src/a.c
  git commit -qam "fix" >/dev/null; git tag v2.0
  FIXC=$(git rev-parse HEAD)

  # 不用 --keep：worktree 必须被清理干净
  OUT=$(bash "$S/verify.sh" "$REPO" "$FIXC" --A v1.0 --B v2.0 --path src/a.c \
        --sym strcpy --run-cmd 'grep -q "strcpy(b,s)" src/a.c' 2>&1)
  WT_N=$(git -C "$REPO" worktree list | wc -l | tr -d ' ')
  [ "$WT_N" = "1" ] && ok "不用 --keep 时临时 worktree 已清理（数量 ${WT_N}）" \
                    || bad "不用 --keep 时残留了 worktree（数量 ${WT_N}）"

  # 用 --keep：worktree 必须**真的存在**
  OUT=$(bash "$S/verify.sh" "$REPO" "$FIXC" --A v1.0 --B v2.0 --path src/a.c \
        --sym strcpy --run-cmd 'grep -q "strcpy(b,s)" src/a.c' --keep 2>&1)
  assert_contains "$OUT" "KEEP:" "--keep 输出了保留提示"
  WT_N2=$(git -C "$REPO" worktree list | wc -l | tr -d ' ')
  [ "$WT_N2" -gt 1 ] && ok "--keep 后 worktree 确实还在（数量 ${WT_N2}）" \
                    || bad "--keep 后 worktree 没有保留（数量 ${WT_N2}）"

  # 提示里给出的路径必须真实存在
  KEPT=$(printf '%s' "$OUT" | grep -E "^[[:space:]]*路径:" | head -1 | sed 's/.*路径: *//')
  if [ -n "$KEPT" ] && [ -d "$KEPT" ]; then
    ok "--keep 提示里的路径真实存在"
  else
    bad "--keep 提示里的路径不存在：${KEPT}"
  fi
  # 提示里必须给出可复制的清理命令
  assert_contains "$OUT" "worktree remove --force" "--keep 给出了手工清理命令"

  # 清理掉保留的 worktree
  git -C "$REPO" worktree list --porcelain | grep '^worktree' | tail -n +2 | sed 's/^worktree //' \
    | while read -r w; do git -C "$REPO" worktree remove --force "$w" >/dev/null 2>&1 || rm -rf "$w"; done
  git -C "$REPO" worktree prune >/dev/null 2>&1 || true
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 26：源码行含空格 —— pickaxe 不能被参数拆分
# ============================================================================
if scenario "fixed_line_with_spaces"; then
  REPO=$(new_repo spaces)
  cd "$REPO" || exit 1
  printf 'int f(void){return 1;}\n' > src/a.c
  git add -A >/dev/null; git commit -qm "v1" >/dev/null; git tag v1.0
  cat > src/a.c <<'EOF'
int f(void) {
    if (s == NULL) {
        return -EINVAL;
    }
    return 0;
}
EOF
  git commit -qam "fix: guard null with early return" >/dev/null
  FIXC=$(git rev-parse HEAD); git tag v2.0

  # 已修复代码里含空格的完整行
  FIXED="$WORKROOT/fixed_with_spaces.txt"
  cat > "$FIXED" <<'EOF'
    if (s == NULL) {
        return -EINVAL;
    }
EOF
  OUT=$(bash "$S/collect.sh" "$REPO" v1.0 v2.0 --path src/a.c --fixed "$FIXED" --min-weight 2 2>&1)
  assert_candidate "$OUT" "$(short_of "$REPO" "$FIXC")" "含空格的源码行能被 pickaxe 命中"

  # 证据明细里应能看到完整的一行（含空格），而不是被拆开
  assert_contains "$OUT" "return -EINVAL;" "证据里保留了完整的源码行"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 27：文件路径含空格 —— 所有脚本都要能处理
# ============================================================================
if scenario "path_with_spaces"; then
  REPO=$(new_repo pathspace)
  cd "$REPO" || exit 1
  mkdir -p "src/my module"
  printf 'int f(void){ BUG_CODE; }\n' > "src/my module/foo.c"
  git add -A >/dev/null; git commit -qm "v1" >/dev/null; git tag v1.0
  printf 'int f(void){ FIXED_CODE; }\n' > "src/my module/foo.c"
  git commit -qam "fix" >/dev/null; git tag v2.0

  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0 v2.0 --path "src/my module/foo.c" \
        --contains "BUG_CODE" 2>&1)
  assert_contains "$OUT" "FIX_VERSION=v2.0" "含空格的路径：版本维度判定正确"

  OUT=$(bash "$S/collect.sh" "$REPO" v1.0 v2.0 --path "src/my module/foo.c" \
        --sym f --min-weight 1 2>&1)
  RC=$?
  [ $RC -eq 0 ] && ok "含空格的路径：collect.sh 正常退出" || bad "含空格的路径：collect.sh 退出码 $RC"
  assert_contains "$OUT" "CAND|" "含空格的路径：collect.sh 产出了候选表"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 28：sibling-path 通道 —— 当前文件不能被算成"兄弟文件"
#
# 旧实现用 grep -v -F "$p\t" 排除目标文件，但双引号里的 \t 不转义成 Tab，
# 过滤根本没生效 —— 目标文件自己被当成 sibling-path 记了一遍证据，
# 权重虚高，还可能把噪声提交顶上来。
# ============================================================================
if scenario "sibling_path_excludes_target"; then
  REPO=$(new_repo sibling)
  cd "$REPO" || exit 1
  printf 'int f(void){return 1;}\n' > src/a.c
  printf 'int g(void){return 1;}\n' > src/b.c
  git add -A >/dev/null; git commit -qm "v1" >/dev/null; git tag v1.0
  # 只改 b.c（真正的兄弟文件）
  printf 'int g(void){return 2;}\n' > src/b.c
  git commit -qam "touch sibling" >/dev/null; git tag v1.1
  # 只改 a.c（目标文件本身）
  printf 'int f(void){return 2;}\n' > src/a.c
  git commit -qam "touch target" >/dev/null; git tag v1.2

  OUT=$(bash "$S/collect.sh" "$REPO" v1.0 v1.2 --path src/a.c --min-weight 1 2>&1)
  assert_contains "$OUT" "sibling-path" "sibling-path 通道有产出"

  # 目标文件 src/a.c 不应出现在 sibling-path 的证据里
  SIB=$(printf '%s' "$OUT" | grep "sibling-path:src/a.c")
  if printf '%s' "$SIB" | grep -q "src/a.c 被改动"; then
    bad "sibling-path 把目标文件自己算成了兄弟文件"
  else
    ok "sibling-path 排除了目标文件本身"
  fi
  # 真正的兄弟文件 src/b.c 应该在里面
  if printf '%s' "$SIB" | grep -q "src/b.c 被改动"; then
    ok "sibling-path 正确识别出兄弟文件 src/b.c"
  else
    bad "sibling-path 没有识别出兄弟文件 src/b.c"
  fi
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 29：run-cmd 与静态判据混用必须报错
#
# 两者对"已修复"的定义不同（命令退出码 vs 内容比对）。
# 混用时 FIX_VERSION 的含义取决于实现细节 —— 必须直接报参数错误，
# 而不是静默忽略其中一部分。
# ============================================================================
if scenario "run_cmd_conflicts_with_static"; then
  REPO=$(new_repo conflict)
  cd "$REPO" || exit 1
  printf 'int f(void){ BUG; }\n' > src/a.c
  git add -A >/dev/null; git commit -qm "v1" >/dev/null; git tag v1.0
  printf 'int f(void){ OK; }\n' > src/a.c
  git commit -qam "fix" >/dev/null; git tag v2.0

  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0 v2.0 --path src/a.c \
        --contains "BUG" --run-cmd 'grep -q BUG src/a.c' 2>&1); RC=$?
  if [ "$RC" -ne 0 ]; then
    ok "run-cmd 与静态判据混用时报错退出（rc=${RC}）"
  else
    bad "run-cmd 与静态判据混用时静默通过"
  fi
  assert_contains "$OUT" "不能与" "说明了不能混用的原因"
  assert_not_contains "$OUT" "FIX_VERSION=" "混用时不输出 FIX_VERSION"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 30：--missing 多值按 AND 语义
# ============================================================================
if scenario "missing_criteria_and_semantics"; then
  REPO=$(new_repo missingand)
  cd "$REPO" || exit 1
  printf 'int f(void){return 1;}\n' > src/a.c
  git add -A >/dev/null; git commit -qm "v1" >/dev/null; git tag v1.0
  # 只补上了 GUARD_A
  printf 'int f(void){ GUARD_A; return 1; }\n' > src/a.c
  git commit -qam "add guard A only" >/dev/null; git tag v1.1
  # GUARD_A 和 GUARD_B 都补上了
  printf 'int f(void){ GUARD_A; GUARD_B; return 1; }\n' > src/a.c
  git commit -qam "add guard B too" >/dev/null; git tag v1.2

  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0 v1.2 --path src/a.c \
        --missing "GUARD_A" --missing "GUARD_B" 2>&1)
  assert_contains "$OUT" "v1.1=VERIFIED_BAD" "--missing 多值：只满足一个时判 BAD（AND 语义）"
  assert_contains "$OUT" "FIX_VERSION=v1.2" "--missing 多值：全部满足才算已修复"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 31：静态判据组合 —— 任一判据仍成立就还是 BAD
# ============================================================================
if scenario "static_criteria_combination"; then
  REPO=$(new_repo staticcombo)
  cd "$REPO" || exit 1
  printf 'int f(void){ BUG_SYMBOL; }\n' > src/a.c
  git add -A >/dev/null; git commit -qm "v1" >/dev/null; git tag v1.0
  # 符号还在，但内容变了 —— 组合判据下仍应判 BAD（符号判据未满足）
  printf 'int f(void){ BUG_SYMBOL; /* changed */ }\n' > src/a.c
  git commit -qam "cosmetic change" >/dev/null; git tag v1.1
  # 符号消失
  printf 'int f(void){ return 0; }\n' > src/a.c
  git commit -qam "remove symbol" >/dev/null; git tag v1.2

  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0 v1.2 --path src/a.c \
        --contains "BUG_SYMBOL" --sym "BUG_SYMBOL" 2>&1)
  assert_contains "$OUT" "v1.1=VERIFIED_BAD" "组合判据：只要有一个判据仍成立就是 BAD"
  assert_contains "$OUT" "FIX_VERSION=v1.2" "组合判据：全部满足才判 GOOD"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 32：脚本健壮性（补充）—— 缺参数、坏路径不能触发 set -u 崩溃
# ============================================================================
if scenario "robustness_extra"; then
  REPO=$(new_repo robust2)
  cd "$REPO" || exit 1
  printf 'int f(void){return 1;}\n' > src/a.c
  git add -A >/dev/null; git commit -qm "v1" >/dev/null; git tag v1.0
  printf 'int f(void){return 2;}\n' > src/a.c
  git commit -qam "fix" >/dev/null; git tag v2.0

  # 不存在的路径 → UNKNOWN，不能崩也不能给假结论
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0 v2.0 --path "src/nonexistent.c" \
        --contains "whatever" 2>&1); RC=$?
  [ "$RC" -ne 0 ] && ok "判据无效 + 路径不存在时报错退出（rc=${RC}）" \
                  || bad "判据无效时静默通过"
  assert_not_contains "$OUT" "FIX_VERSION=" "路径不存在时不输出伪造的 FIX_VERSION"

  # 空 --path
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0 v2.0 --path "" --contains "x" 2>&1); RC=$?
  [ "$RC" -ne 0 ] && ok "空 --path 参数报错退出" || bad "空 --path 参数没有报错"

  # --run-cmd 与 --sym 混用
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0 v2.0 --path src/a.c --sym f \
        --run-cmd 'true' 2>&1); RC=$?
  [ "$RC" -ne 0 ] && ok "--sym 与 --run-cmd 混用时报错退出" || bad "--sym 与 --run-cmd 混用没有报错"

  # version_bisect 不留残留 worktree
  bash "$S/version_bisect.sh" "$REPO" v1.0 v2.0 --path src/a.c --contains "return 1;" >/dev/null 2>&1
  WT_N=$(git -C "$REPO" worktree list | wc -l | tr -d ' ')
  [ "$WT_N" = "1" ] && ok "version_bisect 不残留 worktree" || bad "version_bisect 残留了 ${WT_N} 个 worktree"

  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 34：修复版本未知 —— 省略好版本时按最新代码处理
#
# 常见输入：用户只知道"v1.0.0 上有这个错"，不知道后来有没有修。
# 旧实现要求必须给好版本，这种输入直接报错。
# ============================================================================
if scenario "unknown_good_version"; then
  REPO=$(new_repo unknowngood)
  cd "$REPO" || exit 1
  printf 'int f(void){ BUG_MARKER; }\n' > src/a.c
  git add -A >/dev/null; git commit -qm "v1.0.0" >/dev/null; git tag v1.0.0
  printf 'int f(void){ BUG_MARKER; int noise; }\n' > src/a.c
  git commit -qam "chore: noise (still broken)" >/dev/null; git tag v1.1.0

  # 省略好版本：必须能跑，且要明确说"最新版仍有问题"
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0.0 --path src/a.c --contains "BUG_MARKER" 2>&1)
  RC=$?
  [ "$RC" -eq 0 ] && ok "省略好版本时正常退出" || bad "省略好版本时退出码 ${RC}"
  assert_contains "$OUT" "LATEST_STATUS=BAD" "确认最新代码上问题仍然存在"
  assert_contains "$OUT" "最新代码" "输出里说明了按最新代码处理"
  assert_not_contains "$OUT" "FIX_VERSION=v1" "没有编造修复版本"

  # 显式写 - 应该等价
  OUT2=$(bash "$S/version_bisect.sh" "$REPO" v1.0.0 - --path src/a.c --contains "BUG_MARKER" 2>&1)
  assert_contains "$OUT2" "LATEST_STATUS=BAD" "好版本写成 - 与省略等价"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 35：修复版本未知且**已修复** —— 不能误报"仍有问题"
# ============================================================================
if scenario "unknown_good_version_fixed"; then
  REPO=$(new_repo unknownfixed)
  cd "$REPO" || exit 1
  printf 'int f(void){ BUG_MARKER; }\n' > src/a.c
  git add -A >/dev/null; git commit -qm "v1.0.0" >/dev/null; git tag v1.0.0
  printf 'int f(void){ return 0; }\n' > src/a.c
  git commit -qam "fix" >/dev/null; git tag v1.1.0

  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0.0 --path src/a.c --contains "BUG_MARKER" 2>&1)
  assert_contains "$OUT" "FIX_VERSION=v1.1.0" "修复版本未知时仍能定位到真正的修复版本"
  assert_not_contains "$OUT" "LATEST_STATUS=BAD" "已修复时没有误报「最新版仍有问题」"
  assert_not_contains "$OUT" "REPORT_KIND=" "已修复时不生成未修复报告"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 36：最新版仍未修复 —— 开源项目生成社区 issue 草稿
# ============================================================================
if scenario "report_upstream_issue"; then
  REPO=$(new_repo upstream)
  cd "$REPO" || exit 1
  printf 'int f(void){\n  strcpy(buf, s);\n}\n' > src/a.c
  git add -A >/dev/null; git commit -qm "v1.0.0" >/dev/null; git tag v1.0.0
  printf 'int f(void){\n  int x=1;\n  strcpy(buf, s);\n}\n' > src/a.c
  git commit -qam "chore: still broken" >/dev/null; git tag v1.1.0
  # 开源仓库：remote 指向 GitHub
  git remote add origin https://github.com/example/mylib.git

  printf 'src/a.c:3: error: unsafe copy\n' > "$WORKROOT/report_err.txt"
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0.0 --path src/a.c \
        --contains 'strcpy(buf, s);' --error-file "$WORKROOT/report_err.txt" 2>&1)
  assert_contains "$OUT" "REPORT_KIND=upstream-issue" "识别为开源仓库 → 生成上游 issue 草稿"
  assert_contains "$OUT" "https://github.com/example/mylib/issues/new" "给出了正确的提 issue 入口"
  assert_contains "$OUT" "issue 草稿" "包含了可直接粘贴的 issue 草稿"
  assert_contains "$OUT" "unsafe copy" "草稿里带上了报错原文"
  assert_contains "$OUT" "REPORT_DRAFT_ONLY=yes" "明确标注只是草稿、不会自动发送"
  assert_contains "$OUT" "先搜一下" "提醒用户先搜重避免重复提单"

  # 带上 --run-cmd 时，草稿里要包含复现命令
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0.0 \
        --run-cmd 'grep -q "strcpy(buf, s)" src/a.c' --error-file "$WORKROOT/report_err.txt" 2>&1)
  assert_contains "$OUT" "## 复现步骤" "issue 草稿含复现步骤"
  assert_contains "$OUT" 'grep -q "strcpy(buf, s)" src/a.c' "复现步骤里就是判据命令本身"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 37：最新版仍未修复 —— 私有项目给修改建议（不是 issue）
# ============================================================================
if scenario "report_fix_suggestion"; then
  REPO=$(new_repo privaterep)
  cd "$REPO" || exit 1
  printf 'int f(void){\n  strcpy(buf, s);\n}\n' > src/a.c
  git add -A >/dev/null; git commit -qm "v1.0.0" >/dev/null; git tag v1.0.0
  printf 'int f(void){\n  int x=1;\n  strcpy(buf, s);\n}\n' > src/a.c
  git commit -qam "chore: still broken" >/dev/null; git tag v1.1.0
  # 私有仓库：没有 remote

  printf 'src/a.c:3: error: unsafe copy\n' > "$WORKROOT/report_err2.txt"
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0.0 --path src/a.c \
        --contains 'strcpy(buf, s);' --error-file "$WORKROOT/report_err2.txt" 2>&1)
  assert_contains "$OUT" "REPORT_KIND=fix-suggestion" "私有仓库 → 生成修改建议而不是 issue"
  assert_not_contains "$OUT" "issues/new" "私有仓库不给社区提单入口"
  assert_contains "$OUT" "修改建议" "包含了修改建议"
  assert_contains "$OUT" "不是已经验证过的补丁" "明确说明这不是已验证的修复"
  assert_contains "$OUT" "核对清单" "给出开发人员的核对清单"
  assert_contains "$OUT" "回归测试" "要求补回归测试"
  assert_contains "$OUT" "修复前" "强调测试必须在修复前失败"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 37.5：report.sh --report 生成完整分析报告骨架（预填取证资产）
#
# 报告模式的证据来自阶段 0–5 的脚本。骨架必须由脚本预填锚点卡、版本归属
# 与 VERIFY 行 —— 让模型只补叙述，避免誊写时把「中」写成确定。
# ============================================================================
if scenario "report_scaffold"; then
  REPO=$(new_repo reportscaffold)
  cd "$REPO" || exit 1
  printf 'int f(void){ BUG_MARK; }\n' > src/a.c
  git add -A >/dev/null; git commit -qm "v1.0" >/dev/null; git tag v1.0
  printf 'int f(void){ int noise; BUG_MARK; }\n' > src/a.c
  git commit -qam "chore: noise" >/dev/null; git tag v1.1
  printf 'int f(void){ return 0; }\n' > src/a.c
  git commit -qam "fix: guard null" >/dev/null; git tag v1.2
  CAND=$(git rev-parse HEAD)
  printf 'int f(void){ return 1; }\n' > src/a.c
  git commit -qam "v2.0" >/dev/null; git tag v2.0

  printf 'src/a.c:1: error: BUG_MARK undeclared\n' > "$WORKROOT/scaffold_err.txt"
  printf 'VERIFY|%s|A=pass|B=pass|C=pass\n' "${CAND:0:7}" > "$WORKROOT/scaffold_verify.out"

  OUT=$(bash "$S/report.sh" "$REPO" --report \
        --issue-ref v1.0 --fixed-ref v2.0 --candidate "$CAND" \
        --path src/a.c --range 1,1 \
        --error-file "$WORKROOT/scaffold_err.txt" \
        --verify-file "$WORKROOT/scaffold_verify.out" 2>&1)
  RC=$?
  [ "$RC" -eq 0 ] && ok "--report 正常退出" || bad "--report 退出码 ${RC}"

  for sec in "## 1. 问题现象描述" "## 2. 问题分析" "## 3. 分析结果" \
             "## 4. 解决方案" "## 5. 后续计划与建议"; do
    assert_contains "$OUT" "$sec" "骨架含标准段落：${sec}"
  done
  assert_contains "$OUT" "=== 锚点卡 ===" "预填了锚点卡"
  assert_contains "$OUT" "TAG_SEQUENCE=v1.0 v1.1 v1.2 v2.0" "锚点卡带版本序列"
  assert_contains "$OUT" "修复版本   v1.2" "预填了版本归属（首次包含修复的版本）"
  assert_contains "$OUT" "上个版本   v1.1" "预填了上一个仍含缺陷的版本"
  assert_contains "$OUT" "VERIFY|${CAND:0:7}|A=pass|B=pass|C=pass" "预填了 VERIFY 行"
  assert_contains "$OUT" "fix: guard null" "预填了候选 commit 标题"
  assert_contains "$OUT" "src/a.c:1: error: BUG_MARK undeclared" "预填了报错原文"
  assert_contains "$OUT" "可信度 <待填" "可信度留作占位符，不替模型编造等级"
  assert_contains "$OUT" "不得改写" "明确预填字段不得在叙述中改写"

  # 没有取证资产时也必须能出骨架，并如实标注未预填
  OUT2=$(bash "$S/report.sh" "$REPO" --report --issue-ref v1.0 2>&1)
  assert_contains "$OUT2" "版本归属未预填" "缺 --candidate 时标注未预填而不是编造"
  assert_contains "$OUT2" "未提供 verify.sh 输出" "缺 VERIFY 输入时明确提示"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 38：--fixed 多路径 —— 修复落在第二个文件里也必须被检查到
#
# 与 version_bisect 的多路径 bug 同类：inspect.sh / verify.sh 原来只看
# ${PATHS[0]}，修复落在第二个文件里时"已修复代码行落点"整段为空 ——
# 那是判定"强候选"最直接的证据，丢掉它等于把强候选降成弱候选。
# ============================================================================
if scenario "fixed_lines_multi_path"; then
  REPO=$(new_repo fixedmulti)
  cd "$REPO" || exit 1
  printf 'int a(void){return 1;}\n' > src/a.c
  printf 'int b(void){ BUG_CODE; }\n' > src/b.c
  git add -A >/dev/null; git commit -qm "v1" >/dev/null; git tag v1.0
  printf 'int a(void){return 2;}\n' > src/a.c
  printf 'int b(void){ if(!s) return -EINVAL; return 0; }\n' > src/b.c
  git commit -qam "fix in b.c" >/dev/null; git tag v2.0
  FIXC=$(git rev-parse HEAD)

  FIXED="$WORKROOT/fixed_multi.txt"
  printf 'if(!s) return -EINVAL;\n' > "$FIXED"

  # inspect：第二个文件里的修复行必须被看到
  OUT=$(bash "$S/inspect.sh" "$REPO" "$FIXC" --path src/a.c --path src/b.c --fixed "$FIXED" 2>&1)
  assert_contains "$OUT" "src/b.c" "inspect 检查了第二个路径"
  assert_contains "$OUT" "候选:YES" "inspect 找到了第二个文件里的修复行"

  # verify：修复行 100% 落点，方法 B 应强通过
  OUT=$(bash "$S/verify.sh" "$REPO" "$FIXC" --A v1.0 --B v2.0 \
        --path src/a.c --path src/b.c --fixed "$FIXED" 2>&1)
  assert_contains "$OUT" "B=pass" "verify 的多路径 --fixed 判定通过"
  assert_contains "$OUT" "100% 落点" "verify 判定为修复行 100% 落点"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 39：Node CLI 多 harness 安装器
#
# 覆盖：harness 探测、指令文件写入、幂等、保留用户内容、卸载只删自己写的段。
# 用独立 HOME 隔离，不碰真实用户目录。
# ============================================================================
if scenario "node_cli_multi_harness"; then
  if ! command -v node >/dev/null 2>&1; then
    info "没找到 node —— 跳过多 harness 安装器测试"
    ok "node 不存在时跳过（不算失败）"
  else
    H="$WORKROOT/harness-home"
    mkdir -p "$H/.claude" "$H/.gemini" "$H/.codex"
    export HOME="$H" USERPROFILE="$H"
    CLI="node $ROOT/bin/cli.js"

    OUT=$($CLI list 2>&1)
    assert_contains "$OUT" "Claude Code" "list 列出 Claude Code"
    assert_contains "$OUT" "Codex CLI" "list 列出 Codex CLI"
    assert_contains "$OUT" "Gemini CLI" "list 列出 Gemini CLI"
    assert_contains "$OUT" "Qwen Code" "list 列出 Qwen Code"
    assert_contains "$OUT" "Kimi Code" "list 列出 Kimi Code"
    assert_contains "$OUT" "DeepSeek" "list 列出 DeepSeek Harness"
    assert_contains "$OUT" "opencode" "list 列出 opencode"
    assert_contains "$OUT" "Hermes" "list 列出 Hermes Agent"
    assert_contains "$OUT" "Copilot" "list 列出 GitHub Copilot"

    # 管道下游提前退出（grep -q）关闭管道时，Node 不应因 EPIPE 崩溃；
    # GitHub Actions 的 bash -eo pipefail 会把上游失败当成整个步骤失败。
    EPIPE_OK=1
    for _ep in 1 2 3 4 5 6 7 8; do
      if ! bash -eo pipefail -c "node \"$ROOT/bin/cli.js\" list | grep -q 'Claude Code'" >/dev/null 2>&1; then
        EPIPE_OK=0
        break
      fi
    done
    [ "$EPIPE_OK" = "1" ] && ok "list 输出被管道提前关闭时正常退出（EPIPE）" \
                         || bad "list 输出被管道提前关闭时因 EPIPE 失败"

    # 安装（auto 应探测到 claude/gemini/codex）
    OUT=$($CLI install 2>&1)
    assert_contains "$OUT" "Codex CLI" "auto 探测到 Codex"
    assert_contains "$OUT" "Gemini CLI" "auto 探测到 Gemini"
    [ -f "$H/.claude/skills/defect-resolution/SKILL.md" ] \
      && ok "skill 文件已安装" || bad "skill 文件未安装"
    [ -f "$H/.codex/AGENTS.md" ] && ok "Codex 指引已写入" || bad "Codex 指引未写入"
    [ -f "$H/.gemini/GEMINI.md" ] && ok "Gemini 指引已写入" || bad "Gemini 指引未写入"
    # 未探测到的 harness 不该被写
    [ ! -f "$H/.qwen/QWEN.md" ] && ok "未探测到的 Qwen 不被写入" || bad "未探测到的 Qwen 被写入了"

    # 幂等 + 保留用户内容
    printf '# 我的自定义指引\n\n这是我的项目规则。\n\n用户写在这段后面的内容。\n' \
      > "$H/.codex/AGENTS.md"
    $CLI install --target=codex >/dev/null 2>&1
    assert_contains "$(cat "$H/.codex/AGENTS.md")" "我的项目规则" "重复安装保留了用户原有内容"
    MARKN=$(grep -c 'defect-resolution:begin' "$H/.codex/AGENTS.md")
    [ "$MARKN" = "1" ] && ok "重复安装不产生重复标记段（数量 ${MARKN}）" \
                       || bad "重复安装产生了 ${MARKN} 个标记段"

    # --target=all 应写入全部 harness（含未探测到的）
    $CLI install --target=all >/dev/null 2>&1
    [ -f "$H/.qwen/QWEN.md" ] && ok "--target=all 写入了 Qwen" || bad "--target=all 没写入 Qwen"
    [ -f "$H/.kimi-code/AGENTS.md" ] && ok "--target=all 写入了 Kimi" || bad "--target=all 没写入 Kimi"
    [ -f "$H/.dsh/AGENTS.md" ] && ok "--target=all 写入了 DeepSeek" || bad "--target=all 没写入 DeepSeek"
    [ -f "$H/.opencode/AGENTS.md" ] && ok "--target=all 写入了 opencode" || bad "--target=all 没写入 opencode"
    [ -f "$H/.hermes/AGENTS.md" ] && ok "--target=all 写入了 Hermes" || bad "--target=all 没写入 Hermes"

    # 未知 target 必须报错
    OUT=$($CLI install --target=not-a-harness 2>&1); RC=$?
    [ "$RC" -ne 0 ] && ok "未知 harness 报错退出" || bad "未知 harness 没有报错"
    assert_contains "$OUT" "未知的 harness" "未知 harness 给出了可选值"

    # 卸载：只删本工具写的段，保留用户内容
    $CLI uninstall >/dev/null 2>&1
    [ ! -d "$H/.claude/skills/defect-resolution" ] && ok "卸载删除了 skill 目录" || bad "卸载没删 skill 目录"
    [ -f "$H/.codex/AGENTS.md" ] && ok "卸载保留了用户的 AGENTS.md" || bad "卸载删掉了用户的 AGENTS.md"
    assert_contains "$(cat "$H/.codex/AGENTS.md")" "我的项目规则" "卸载保留了用户写的内容"
    assert_not_contains "$(cat "$H/.codex/AGENTS.md")" "defect-resolution:begin" "卸载移除了本工具写的标记段"
    if [ -f "$H/.gemini/GEMINI.md" ]; then
      assert_not_contains "$(cat "$H/.gemini/GEMINI.md")" "defect-resolution:begin" "Gemini 指引也已清除"
    else
      ok "Gemini 指引已清除（文件为空或被删除）"
    fi
  fi
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 40：判据命令超时 —— 不能卡死，也不能把超时当成"已修复"
#
# 背景：--run-cmd 执行的是用户给的命令。它可能永远不返回（等网络、等 stdin、
# 跑不完的测试、起了守护进程）。没有截止时间时 bisect 会一直挂在那个提交上，
# 整个取证流程看起来"卡死"。
#
# 两条必须同时成立的性质：
#   1. **会返回** —— 超时后杀掉整棵进程树，流程继续。
#   2. **不撒谎** —— 超时归入 UNKNOWN，绝不能当成 GOOD（缺陷已消失）。
#      "我没能在合理时间内得到结论" ≠ "缺陷已消失"。
#      把它当成 GOOD 会输出一个基于超时假象的修复结论，比没有结论糟糕得多。
# ============================================================================
if scenario "criterion_timeout"; then
  REPO=$(new_repo timeout)
  cd "$REPO" || exit 1
  printf 'int f(void){ BUG_MARKER; return 1; }\n' > src/a.c
  git add -A >/dev/null; git commit -qm "v1" >/dev/null; git tag v1.0
  printf 'int f(void){ return 1; }\n' > src/a.c
  git commit -qam "fix" >/dev/null; git tag v1.1

  # ① 超时的判据 → 版本判 UNKNOWN，不产出 FIX_VERSION
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0 v1.1 \
        --run-cmd 'sleep 300' --timeout 2 2>&1); RC=$?
  [ "$RC" -ne 124 ] && ok "超时的判据没有把脚本卡死（脚本正常返回）" \
                    || bad "判据超时后脚本被拖死"
  assert_contains "$OUT" "v1.0=UNKNOWN" "超时判据 → 该版本判 UNKNOWN"
  assert_contains "$OUT" "v1.1=UNKNOWN" "超时判据 → 该版本判 UNKNOWN"
  assert_not_contains "$OUT" "v1.1=GOOD" "超时没有被当成 GOOD（缺陷已消失）"
  assert_contains "$OUT" "FIX_VERSION=" "超时时不产出伪造的 FIX_VERSION"
  assert_not_contains "$OUT" "FIX_VERSION=v1.1" "超时时不产出伪造的 FIX_VERSION（值）"

  # ② 超时应杀掉**整棵进程树** —— 只杀顶层会留下孤儿进程继续跑
  #    （make → cc → ld 这种嵌套很常见）。孤儿进程会继续占资源、
  #    甚至持有终端/文件锁，让"杀掉了"变成假象。
  GCFILE="$WORKROOT/timeout_gc.pid"
  rm -f "$GCFILE"
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0 v1.1 \
        --run-cmd "sleep 300 & echo \$! > '$GCFILE'; sleep 300" --timeout 2 2>&1)
  sleep 1
  if [ -f "$GCFILE" ]; then
    GC=$(tr -dc '0-9' < "$GCFILE")
    if [ -n "$GC" ] && kill -0 "$GC" 2>/dev/null; then
      bad "超时后孙进程仍在运行（${GC}）—— 进程树没被整棵杀掉"
      kill -KILL "$GC" 2>/dev/null || true
    else
      ok "超时后整棵进程树被杀掉（孙进程已退出）"
    fi
  else
    info "判据没留下 pid 文件（可能没跑到那步）—— 跳过进程树检查"
    ok "进程树检查跳过（不算失败）"
  fi

  # ③ 正常判据不受影响 —— 超时保护不能把正常路径也搞坏
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0 v1.1 \
        --run-cmd 'grep -q BUG_MARKER src/a.c' 2>&1)
  assert_contains "$OUT" "v1.0=VERIFIED_BAD" "正常判据：缺陷在的版本仍判 BAD"
  assert_contains "$OUT" "v1.1=VERIFIED_GOOD" "正常判据：已修复的版本仍判 GOOD"
  assert_contains "$OUT" "FIX_VERSION=v1.1" "正常判据：仍能定位到修复版本"

  # ④ 非法 --timeout 必须报错 —— 悄悄退回默认值比报错更难察觉
  #    （用户以为设了 10 秒，实际跑满默认的 300 秒）
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0 v1.1 \
        --run-cmd 'true' --timeout abc 2>&1); RC=$?
  [ "$RC" -ne 0 ] && ok "非法 --timeout 报错退出（rc=${RC}）" \
                  || bad "非法 --timeout 被静默接受"
  assert_contains "$OUT" "timeout" "非法 --timeout 给出了原因"

  # ⑤ verify.sh 的方法 A：所有提交都被跳过时**不能**报"方法 A 通过"
  #    git 在全部跳过时输出 "The first 'bad' commit could be any of:"，
  #    它同样含有 "first 'bad' commit" 字样 —— 会被朴素正则误匹配成
  #    "成功定位到 first bad commit"。那是一个基于超时假象的假结论。
  OUT=$(bash "$S/verify.sh" "$REPO" v1.1 --A v1.0 --B v1.1 \
        --run-cmd 'sleep 300' --timeout 2 2>&1)
  assert_not_contains "$OUT" "A=pass" "全部提交被跳过时方法 A 不报通过"
  assert_contains "$OUT" "A=inconclusive" "全部提交被跳过时方法 A 判为 inconclusive"
  assert_contains "$OUT" "所有提交都被跳过" "说明了为什么没能验证"

  # ⑥ **criterion.sh 的判据退出码必须透传** —— 防 P0 复发的关键测试。
  #
  #    历史：verify.sh 曾为"无 timeout 命令的平台（macOS）"内联过一份回退
  #    实现，它把判据的退出码丢掉了（`wait ... || true`），rc 停在初始化值
  #    125 —— 于是**判据返回 0 或 1 都被当成跳过**。macOS 走的正是那条分支：
  #    方法 A 的 bisect 把每个提交都跳过，永远得不出结论。而当时的测试全绿
  #    （本机与 Linux CI 都有 timeout，走另一条分支；macOS CI 没跑过）。
  #
  #    现在 criterion.sh 复用 lib.sh 的 dr_run_criterion，只有一条执行路径，
  #    不再有"有没有 timeout 命令"的分叉。所以这里直接验证生成的判据脚本
  #    的退出码透传 —— 这在任何平台都能跑，也覆盖了 macOS 的关切。
  #    用 --keep 保留临时目录，取出真实生成的 criterion.sh 来测。
  #
  #    路径来源用 verify.sh 自己打印的 KEEP 行，而不是 git worktree list：
  #    --keep 的 worktree 会**跨运行累积**（历史运行留下的不会被清理），
  #    worktree list 里混杂着旧运行的残留，head -1 拿到哪个是不确定的。
  KEEP_OUT=$(bash "$S/verify.sh" "$REPO" v1.1 --A v1.0 --B v1.1 \
       --run-cmd 'exit 0' --timeout 5 --keep 2>&1)
  KEEPT=$(printf '%s\n' "$KEEP_OUT" | sed -n 's/^  路径: //p' | head -1)
  # 防线：KEEPT 必须真的含 criterion.sh 才继续 —— 不确定就不动任何东西
  if [ -n "$KEEPT" ] && [ -f "$KEEPT/../criterion.sh" ]; then
    CRIT_DIR="$KEEPT/.."
    CRIT_FILE="$KEEPT/../criterion.sh"
    UCF="$KEEPT/../user_criterion.sh"
    # 生成的判据脚本引用 USERCMD 路径 —— 我们重写它的内容来喂入不同退出码
    printf '#!/usr/bin/env bash\nexit 0\n' > "$UCF"
    bash "$CRIT_FILE" >/dev/null 2>&1
    [ "$?" = "0" ] && ok "criterion.sh：判据返回 0 → exit 0（缺陷仍在）" \
                    || bad "criterion.sh：判据返回 0 的退出码透传失败"
    printf '#!/usr/bin/env bash\nexit 1\n' > "$UCF"
    bash "$CRIT_FILE" >/dev/null 2>&1
    [ "$?" = "1" ] && ok "criterion.sh：判据返回 1 → exit 1（缺陷已消失）" \
                    || bad "criterion.sh：判据返回 1 的退出码透传失败（P0 复发！）"
    printf '#!/usr/bin/env bash\nexit 42\n' > "$UCF"
    bash "$CRIT_FILE" >/dev/null 2>&1
    [ "$?" = "125" ] && ok "criterion.sh：判据返回 42 → exit 125（跳过）" \
                     || bad "criterion.sh：非预期退出码没有被翻译成跳过"
    # 超时也要正确：睡 300 秒但只给 2 秒
    printf '#!/usr/bin/env bash\nsleep 300\n' > "$UCF"
    TMO=$(bash "$CRIT_FILE" 2>&1 >/dev/null); TMO_RC=$?
    [ "$TMO_RC" = "125" ] && ok "criterion.sh：判据超时 → exit 125（跳过）" \
                          || bad "criterion.sh：超时退出码错误（rc=${TMO_RC}）"
    assert_contains "$TMO" "判据超时" "criterion.sh：超时给了可读的原因"
    # 清理（只删本次确认过的临时目录）
    git -C "$REPO" worktree remove --force "$KEEPT" >/dev/null 2>&1 || true
    rm -rf "$CRIT_DIR" 2>/dev/null || true
  else
    info "没找到保留的 worktree 或 criterion.sh —— 跳过"
    ok "criterion.sh 透传测试跳过（不算失败）"
  fi

  # ⑦ 无 timeout 命令的完整链路：lib.sh 的 dr_exec_with_timeout 是**纯 bash**
  #    实现（不依赖 coreutils timeout），criterion.sh 又复用它 —— 所以
  #    "macOS 没有 timeout"这件事在两条路径上都已由同一份代码兜住。
  #    这里验证 dr_exec_with_timeout 本身在正常/超时两态下的行为契约。
  #    （隔离 PATH 的方式在 Git Bash 上不可行：git 依赖 Windows 系统路径。）
  td=$(mktemp -d)
  . "$S/lib.sh"
  dr_exec_with_timeout "$td" 'exit 0' 5 >/dev/null 2>&1
  [ "$?" = "0" ] && ok "dr_exec_with_timeout：正常命令退出码透传（0）" \
                  || bad "dr_exec_with_timeout：退出码 0 透传失败"
  ( dr_exec_with_timeout "$td" 'exit 1' 5 >/dev/null 2>&1 )
  [ "$?" = "1" ] && ok "dr_exec_with_timeout：退出码 1 透传（set -e 安全的子 shell）" \
                  || bad "dr_exec_with_timeout：退出码 1 透传失败"
  dr_exec_with_timeout "$td" 'sleep 300' 2 >/dev/null 2>&1
  [ "$?" = "124" ] && ok "dr_exec_with_timeout：超时返回 124" \
                   || bad "dr_exec_with_timeout：超时返回码错误"
  [ "$DR_EXEC_STATUS" = "timeout" ] && ok "dr_exec_with_timeout：超时状态标记正确" \
                                    || bad "dr_exec_with_timeout：DR_EXEC_STATUS 不是 timeout"
  rm -rf "$td" 2>/dev/null || true

  # ⑧ 环境变量 DR_CRITERION_TIMEOUT 与 --timeout 的校验口径必须一致
  #    （曾出现：--timeout abc 报错，环境变量 abc 却静默用默认值 ——
  #    用户以为设了 10 秒实际跑满 300 秒，比报错更难察觉）
  OUT=$(DR_CRITERION_TIMEOUT=abc bash "$S/version_bisect.sh" "$REPO" v1.0 v1.1 \
        --run-cmd 'true' 2>&1); RC=$?
  [ "$RC" -ne 0 ] && ok "非法环境变量 DR_CRITERION_TIMEOUT 报错退出（rc=${RC}）" \
                  || bad "非法环境变量被静默接受"
  assert_contains "$OUT" "DR_CRITERION_TIMEOUT" "环境变量报错时指明来源"
  # 合法的环境变量应生效（5 秒超时 → UNKNOWN 而不是 GOOD）
  OUT=$(DR_CRITERION_TIMEOUT=5 bash "$S/version_bisect.sh" "$REPO" v1.0 v1.1 \
        --run-cmd 'sleep 300' 2>&1)
  assert_contains "$OUT" "UNKNOWN" "合法环境变量生效（超时 → UNKNOWN）"

  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 41：完整分析报告模式 —— SKILL.md / reference / README 三方一致
#
# 报告模式是文档形态（结构 + 写作规则），没有可执行逻辑可测，
# 所以这里测的是"文档之间不能漂移"：reference 存在且结构完整，
# SKILL.md 记录了模式并引用 reference，README 中英文都写到了它。
# ============================================================================
if scenario "analysis_report_mode"; then
  SKILLMD="$ROOT/SKILL.md"
  REF="$ROOT/references/analysis-report.md"

  [ -f "$REF" ] && ok "references/analysis-report.md 存在" \
                || bad "references/analysis-report.md 缺失"

  # 五个标准段落必须都在 —— 少一段就不是那份结构
  for sec in "## 1. 问题现象描述" "## 2. 问题分析" "## 3. 分析结果" \
             "## 4. 解决方案" "## 5. 后续计划与建议"; do
    if grep -qF "$sec" "$REF" 2>/dev/null; then
      ok "分析报告含标准段落：${sec}"
    else
      bad "分析报告缺标准段落：${sec}"
    fi
  done

  # 段落必须能对应到取证资产，否则报告会脱离证据来源
  if grep -qF "verify.sh" "$REF" && grep -qF "inspect.sh" "$REF" && grep -qF "阶段" "$REF"; then
    ok "分析报告记录了与取证脚本/阶段的映射"
  else
    bad "分析报告缺与取证脚本/阶段的映射"
  fi

  # 可信度不可省略 —— 叙述化最容易丢的就是不确定性
  grep -qF "可信度" "$REF" && ok "分析报告要求保留可信度" || bad "分析报告没有要求保留可信度"

  grep -qF "完整分析报告" "$SKILLMD" \
    && ok "SKILL.md 记录了完整分析报告模式" || bad "SKILL.md 缺完整分析报告模式"
  grep -qF "references/analysis-report.md" "$SKILLMD" \
    && ok "SKILL.md 引用了 analysis-report.md" || bad "SKILL.md 没有引用 analysis-report.md"

  grep -qF "完整分析报告" "$ROOT/README.md" \
    && ok "README 记录了完整分析报告模式" || bad "README 缺完整分析报告模式"
  grep -qF "full analysis report" "$ROOT/README_EN.md" \
    && ok "README_EN 记录了完整分析报告模式" || bad "README_EN 缺完整分析报告模式"

  # README 必须列出五段结构（不能只有一段话），中英文一致
  if grep -qF "1. **问题现象描述**" "$ROOT/README.md" \
     && grep -qF "5. **后续计划与建议**" "$ROOT/README.md"; then
    ok "README 列出完整分析报告的五段结构"
  else
    bad "README 没有列出完整分析报告的五段结构"
  fi
  if grep -qF "1. **Problem description**" "$ROOT/README_EN.md" \
     && grep -qF "5. **Follow-up and recommendations**" "$ROOT/README_EN.md"; then
    ok "README_EN lists the five report sections"
  else
    bad "README_EN does not list the five report sections"
  fi

  # 触发词：让模型在用户说「输出分析报告」时更早切换到报告模式
  grep -qF "输出分析报告" "$SKILLMD" \
    && ok "frontmatter 触发词含「输出分析报告」" || bad "frontmatter 触发词缺「输出分析报告」"

  # 脱敏：参考样例只保留结构与写法，不允许残留「真实客户」等案例指向
  grep -qF "## 脱敏约定" "$REF" \
    && ok "分析报告文档记录了脱敏约定" || bad "分析报告文档缺脱敏约定"
  if grep -qF "真实客户" "$REF" "$SKILLMD" "$ROOT/README.md" "$ROOT/README_EN.md" "$ROOT/DESIGN.md" "$ROOT/CHANGELOG.md"; then
    bad "文档仍提及「真实客户」样例"
  else
    ok "文档未提及「真实客户」样例（参考样例已脱敏）"
  fi
mark_done
fi

# ============================================================================
# 场景 42：tag 形态 —— annotated/lightweight 混合、tagger date 与拓扑相反、
#          同一 commit 多个 tag、非 commit 对象 tag、区间外 tag
# ============================================================================
if scenario "tag_forms_and_sequence"; then
  REPO=$(new_repo tagforms)
  cd "$REPO" || exit 1
  printf 'int f(void){ BUG_MARKER; }\n' > src/a.c
  git add -A >/dev/null; git commit -qm "v0.9.0" >/dev/null; git tag v0.9.0
  printf 'int f(void){ BUG_MARKER; int a; }\n' > src/a.c
  git commit -qam "v1.0.0" >/dev/null; git tag v1.0.0
  # 指向 blob 的 tag 不是发布版本，必须被忽略
  git tag blobtag "$(git rev-parse HEAD:src/a.c)"
  printf 'int f(void){ BUG_MARKER; int b; }\n' > src/a.c
  git commit -qam "v1.1.0" >/dev/null
  GIT_COMMITTER_DATE="2030-01-01T00:00:00" git tag -a v1.1.0 -m "late annotated tag"
  printf 'int f(void){ FIXED_MARKER; }\n' > src/a.c
  git commit -qam "fix" >/dev/null
  FIXT=$(git rev-parse HEAD)
  GIT_COMMITTER_DATE="2000-01-01T00:00:00" git tag -a v1.2.0 -m "early annotated tag"
  git tag v1.2
  # 指向 tree 的 annotated tag 也要被忽略
  git tag -a treetag -m "tree tag" "$(git rev-parse "HEAD^{tree}")"
  printf 'int f(void){ FIXED_MARKER; int c; }\n' > src/a.c
  git commit -qam "later" >/dev/null; git tag v2.0

  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0.0 v2.0 --path src/a.c \
        --contains BUG_MARKER 2>&1); RC=$?
  [ "$RC" -eq 0 ] && ok "混合 tag / 非 commit 对象 tag 下 version_bisect 正常退出" \
                  || bad "version_bisect 退出码 ${RC}"
  assert_contains "$OUT" "TAG_SEQUENCE=v1.0.0 v1.1.0 v1.2 v1.2.0 v2.0" "版本序列按拓扑排序且包含 annotated tag"
  assert_contains "$OUT" "v1.1.0=VERIFIED_BAD" "annotated tag 进入逐版本判定（未被丢弃）"
  assert_contains "$OUT" "v1.2=VERIFIED_GOOD" "同一 commit 的多个 tag 都参与判定"
  assert_contains "$OUT" "v1.2.0=VERIFIED_GOOD" "annotated tag v1.2.0 判定正确"
  assert_contains "$OUT" "FIX_VERSION=v1.2" "同 commit 多 tag 用确定性规则选出规范版本"
  assert_contains "$OUT" "STILL_BROKEN_BEFORE=v1.1.0" "tagger date 相反时上一个缺陷版本仍按拓扑得出"
  assert_not_contains "$OUT" "v0.9.0=" "问题版本之前的 tag 不进入序列"

  OUT=$(bash "$S/anchor.sh" "$REPO" v1.0.0 v2.0 2>&1)
  assert_contains "$OUT" "TAG_SEQUENCE=v1.0.0 v1.1.0 v1.2 v1.2.0 v2.0" "anchor 与 version_bisect 共用同一版本序列"

  OUT=$(bash "$S/inspect.sh" "$REPO" "$FIXT" --path src/a.c 2>&1)
  assert_contains "$OUT" "首次包含该修复的发布版本: v1.2" "inspect：annotated/lightweight 混合归属正确"
  assert_contains "$OUT" "上一个发布版本（仍含此缺陷）: v1.1.0" "inspect：拓扑顺序下的上个版本正确"

  OUT=$(bash "$S/verify.sh" "$REPO" "$FIXT" --A v1.0.0 --B v2.0 --path src/a.c --sym BUG_MARKER 2>&1)
  assert_contains "$OUT" "修复版本   v1.2" "verify 头部：annotated tag 版本归属正确"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 43：多发布线 —— 维护分支被 merge 回主干后仍是独立发布线
# ============================================================================
if scenario "release_line_merge_not_merged"; then
  REPO=$(new_repo mlines)
  cd "$REPO" || exit 1
  printf 'int f(void){ BUG_MARKER; }\n' > src/a.c
  echo base > src/b.c
  git add -A >/dev/null; git commit -qm "v1.0.0" >/dev/null
  git tag -a v1.0.0 -m "v1.0.0"

  git checkout -q -b stable-1.0
  printf 'int f(void){ FIXED_MARKER; }\n' > src/a.c
  git commit -qam "fix on stable" >/dev/null
  STABLE_FIX=$(git rev-parse HEAD)
  GIT_COMMITTER_DATE="2030-01-01T00:00:00" git tag -a v1.0.1 -m "late stable tag"

  git checkout -q main
  echo "main dev" > src/main_only.c
  git add -A >/dev/null; git commit -qm "main dev" >/dev/null
  git merge -q --no-ff stable-1.0 -m "merge stable into main" >/dev/null
  echo "main more" >> src/main_only.c
  git commit -qam "main later" >/dev/null
  GIT_COMMITTER_DATE="2000-01-01T00:00:00" git tag -a v2.0.0 -m "early main tag"

  # 同一修复进入了 stable 与 main 两条发布线：必须分别归属，标记歧义
  OUT=$(bash "$S/inspect.sh" "$REPO" "$STABLE_FIX" --path src/a.c 2>&1)
  assert_contains "$OUT" "多条发布线" "merge 后仍识别出两条发布线"
  assert_contains "$OUT" "修复版本=v1.0.1" "stable 发布线归属 v1.0.1"
  assert_contains "$OUT" "修复版本=v2.0.0" "main 发布线归属 v2.0.0"
  assert_contains "$OUT" "上一个含缺陷版本=v1.0.0" "两条线的上个缺陷版本都是 v1.0.0"
  assert_not_contains "$OUT" "首次包含该修复的发布版本: v1.0.1" "多发布线时不随意择一"

  # version_bisect：按 good 所在的发布线分别处理，不把两条线混成一个线性序列
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0.0 v1.0.1 --path src/a.c --contains BUG_MARKER 2>&1)
  assert_contains "$OUT" "TAG_SEQUENCE=v1.0.0 v1.0.1" "stable 线版本序列独立"
  assert_contains "$OUT" "FIX_VERSION=v1.0.1" "stable 线首次修复版本正确"

  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0.0 v2.0.0 --path src/a.c --contains BUG_MARKER 2>&1)
  assert_contains "$OUT" "TAG_SEQUENCE=v1.0.0 v2.0.0" "main 线版本序列不含 stable tag"
  assert_not_contains "$OUT" "v1.0.1" "main 线判定不混入维护分支版本"
  assert_contains "$OUT" "FIX_VERSION=v2.0.0" "main 线首次修复版本正确"

  OUT=$(bash "$S/anchor.sh" "$REPO" v1.0.0 v1.0.1 2>&1)
  assert_contains "$OUT" "TAG_SEQUENCE=v1.0.0 v1.0.1" "anchor stable 线序列正确"
  OUT=$(bash "$S/anchor.sh" "$REPO" v1.0.0 v2.0.0 2>&1)
  assert_contains "$OUT" "TAG_SEQUENCE=v1.0.0 v2.0.0" "anchor main 线序列正确"
  assert_not_contains "$OUT" "v1.0.1" "anchor main 线不混入 stable tag"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 44：cherry-pick / backport —— 两条发布线上是两个不同 commit
# ============================================================================
if scenario "cherry_pick_two_lines"; then
  REPO=$(new_repo cherry)
  cd "$REPO" || exit 1
  printf 'int f(void){ BUG_MARKER; }\n' > src/a.c
  git add -A >/dev/null; git commit -qm "v1.0.0" >/dev/null; git tag v1.0.0

  git checkout -q -b stable-1.0
  printf 'int f(void){ FIXED_MARKER; }\n' > src/a.c
  git commit -qam "fix: backport target (stable)" >/dev/null
  STABLE_FIX=$(git rev-parse HEAD)
  git tag v1.0.1

  git checkout -q main
  # main 先有一笔独立改动，确保 cherry-pick 落在不同父提交上（否则同一秒内
  # 相同父/树/作者/消息会产生相同哈希，不再是"两个独立 commit"）
  printf 'int g(void){ return 0; }\n' > src/other.c
  git add -A >/dev/null; git commit -qm "main: unrelated change" >/dev/null
  git cherry-pick "$STABLE_FIX" >/dev/null 2>&1
  MAIN_FIX=$(git rev-parse HEAD)
  git tag v2.0.0

  [ "$STABLE_FIX" != "$MAIN_FIX" ] && ok "cherry-pick 产生两个不同的 commit" \
                                   || bad "cherry-pick 没有产生独立 commit"

  OUT=$(bash "$S/inspect.sh" "$REPO" "$STABLE_FIX" --path src/a.c 2>&1)
  assert_contains "$OUT" "首次包含该修复的发布版本: v1.0.1" "stable 侧修复只归属 stable 发布线"
  assert_contains "$OUT" "上一个发布版本（仍含此缺陷）: v1.0.0" "stable 侧上个版本正确"
  assert_not_contains "$OUT" "v2.0.0" "cherry-pick 内容等价不等于包含关系"

  OUT=$(bash "$S/inspect.sh" "$REPO" "$MAIN_FIX" --path src/a.c 2>&1)
  assert_contains "$OUT" "首次包含该修复的发布版本: v2.0.0" "main 侧修复归属 main 发布线"
  assert_not_contains "$OUT" "v1.0.1" "main 侧不混入 stable 版本"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 45：多发布线分别出现不同修复状态
# ============================================================================
if scenario "multi_release_line_statuses"; then
  REPO=$(new_repo mlstatus)
  cd "$REPO" || exit 1
  printf 'int f(void){ BUG_MARKER; }\n' > src/a.c
  git add -A >/dev/null; git commit -qm "v1.0.0" >/dev/null; git tag v1.0.0

  git checkout -q -b stable-1.0
  printf 'int f(void){ FIXED_MARKER; }\n' > src/a.c
  git commit -qam "fix on stable" >/dev/null; git tag v1.0.1

  git checkout -q main
  printf 'int f(void){ BUG_MARKER; int n; }\n' > src/a.c
  git commit -qam "main still broken" >/dev/null; git tag v2.0.0

  # --all-versions 列出所有发布线并逐线判定
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0.0 - --all-versions --path src/a.c \
        --contains BUG_MARKER 2>&1)
  assert_contains "$OUT" "RELEASE_LINE_COUNT=2" "--all-versions 输出两条发布线"
  assert_contains "$OUT" "LINE_1_FIX_VERSION=v1.0.1" "stable 线判定为已修复到 v1.0.1"
  assert_contains "$OUT" "LINE_2_ATTRIBUTION_STATUS=NO_VERIFIED_GOOD" "main 线仍为缺陷且不冒充修复"
  assert_contains "$OUT" "ATTRIBUTION_STATUS=MULTIPLE_RELEASE_LINES" "多发布线结果标记为歧义"
  if printf '%s\n' "$OUT" | grep -qx 'FIX_VERSION='; then
    ok "多发布线不输出顶层唯一 FIX_VERSION"
  else
    bad "多发布线输出了顶层 FIX_VERSION"
  fi

  # 不给 --all-versions：按 good=v2.0.0 只落在 main 线
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0.0 v2.0.0 --path src/a.c --contains BUG_MARKER 2>&1)
  assert_contains "$OUT" "RELEASE_LINE_COUNT=1" "按 good 锁定单一发布线"
  assert_contains "$OUT" "TAG_SEQUENCE=v1.0.0 v2.0.0" "main 线序列正确"
  assert_not_contains "$OUT" "v1.0.1" "单一发布线判定不混入其它线"
  assert_contains "$OUT" "ATTRIBUTION_STATUS=NO_VERIFIED_GOOD" "main 线未修复时如实报告"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 46：UNKNOWN 缺口、回归与非单调状态
# ============================================================================
if scenario "unknown_gap_and_regression"; then
  # ① BAD → UNKNOWN → GOOD：不能输出确定的 FIX_VERSION
  REPO=$(new_repo gap)
  cd "$REPO" || exit 1
  printf 'int f(void){ BADMARK; }\n' > src/a.c; git add -A >/dev/null
  git commit -qm "v1.0" >/dev/null; git tag v1.0
  printf 'int f(void){ UNKMARK; }\n' > src/a.c; git commit -qam "v1.1" >/dev/null; git tag v1.1
  printf 'int f(void){ FIXED; }\n' > src/a.c; git commit -qam "v1.2" >/dev/null; git tag v1.2
  CMD='if grep -q BADMARK src/a.c; then exit 0; fi; if grep -q UNKMARK src/a.c; then exit 125; fi; exit 1'

  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0 v1.2 --run-cmd "$CMD" 2>&1)
  assert_contains "$OUT" "v1.0=VERIFIED_BAD" "gap 场景：v1.0 为 VERIFIED_BAD"
  assert_contains "$OUT" "v1.1=UNKNOWN" "gap 场景：v1.1 为 UNKNOWN"
  assert_contains "$OUT" "v1.2=VERIFIED_GOOD" "gap 场景：v1.2 为 VERIFIED_GOOD"
  assert_contains "$OUT" "ATTRIBUTION_STATUS=UNKNOWN_GAP" "BAD→UNKNOWN→GOOD 标记为 UNKNOWN_GAP"
  assert_not_contains "$OUT" "FIX_VERSION=v1.2" "BAD→UNKNOWN→GOOD 不输出确定 FIX_VERSION"
  assert_contains "$OUT" "EARLIEST_VERIFIED_GOOD=v1.2" "给出最早已验证修复版本"
  assert_contains "$OUT" "LAST_VERIFIED_BAD=v1.0" "给出最后已验证坏版本"
  assert_contains "$OUT" "UNKNOWN_GAP=v1.1" "给出 UNKNOWN 缺口版本"

  # ② UNKNOWN → GOOD：缺少已证实的坏版本基线
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.1 v1.2 --run-cmd "$CMD" 2>&1)
  assert_contains "$OUT" "ATTRIBUTION_STATUS=NO_VERIFIED_BAD" "UNKNOWN→GOOD 标记为 NO_VERIFIED_BAD"
  assert_not_contains "$OUT" "FIX_VERSION=v1.2" "UNKNOWN→GOOD 不输出 FIX_VERSION"
  assert_contains "$OUT" "EARLIEST_VERIFIED_GOOD=v1.2" "UNKNOWN→GOOD 仍报告最早 GOOD"
  assert_contains "$OUT" "UNKNOWN_GAP=v1.1" "UNKNOWN→GOOD 记录缺口"

  # ③ BAD → BAD → GOOD：可以确认
  REPO2=$(new_repo bbg)
  cd "$REPO2" || exit 1
  printf 'int f(void){ BADMARK; }\n' > src/a.c; git add -A >/dev/null
  git commit -qm "v1.0" >/dev/null; git tag v1.0
  printf 'int f(void){ BADMARK; int n1; }\n' > src/a.c; git commit -qam "v1.1" >/dev/null; git tag v1.1
  printf 'int f(void){ FIXED; }\n' > src/a.c; git commit -qam "v1.2" >/dev/null; git tag v1.2
  OUT=$(bash "$S/version_bisect.sh" "$REPO2" v1.0 v1.2 --run-cmd 'grep -q BADMARK src/a.c' 2>&1)
  assert_contains "$OUT" "ATTRIBUTION_STATUS=VERIFIED" "BAD→BAD→GOOD 确认首次修复"
  assert_contains "$OUT" "FIX_VERSION=v1.2" "BAD→BAD→GOOD 输出 FIX_VERSION"
  assert_contains "$OUT" "STILL_BROKEN_BEFORE=v1.1" "BAD→BAD→GOOD 上个缺陷版本为 v1.1"
  assert_contains "$OUT" "LAST_VERIFIED_BAD=v1.1" "BAD→BAD→GOOD 的最后坏版本为 v1.1"

  # ④ BAD → UNKNOWN → UNKNOWN：没有任何 GOOD
  REPO3=$(new_repo buu)
  cd "$REPO3" || exit 1
  printf 'int f(void){ BADMARK; }\n' > src/a.c; git add -A >/dev/null
  git commit -qm "v1.0" >/dev/null; git tag v1.0
  printf 'int f(void){ UNKMARK; }\n' > src/a.c; git commit -qam "v1.1" >/dev/null; git tag v1.1
  printf 'int f(void){ UNKMARK; int n; }\n' > src/a.c; git commit -qam "v1.2" >/dev/null; git tag v1.2
  OUT=$(bash "$S/version_bisect.sh" "$REPO3" v1.0 v1.2 --run-cmd "$CMD" 2>&1)
  assert_contains "$OUT" "ATTRIBUTION_STATUS=NO_VERIFIED_GOOD" "BAD→UNKNOWN→UNKNOWN 不声称已修复"
  assert_not_contains "$OUT" "FIX_VERSION=v" "没有 GOOD 时不输出 FIX_VERSION"

  # ⑤ GOOD → GOOD：没有已验证的坏基线
  REPO4=$(new_repo gg)
  cd "$REPO4" || exit 1
  printf 'int f(void){ FIXED; }\n' > src/a.c; git add -A >/dev/null
  git commit -qm "v1.0" >/dev/null; git tag v1.0
  printf 'int f(void){ FIXED; int n; }\n' > src/a.c; git commit -qam "v1.1" >/dev/null; git tag v1.1
  OUT=$(bash "$S/version_bisect.sh" "$REPO4" v1.0 v1.1 --run-cmd 'exit 1' 2>&1)
  assert_contains "$OUT" "ATTRIBUTION_STATUS=NO_VERIFIED_BAD" "GOOD→GOOD 标记 NO_VERIFIED_BAD"
  assert_not_contains "$OUT" "FIX_VERSION=v1" "GOOD→GOOD 不输出 FIX_VERSION"

  # ⑥ BAD → GOOD → BAD：缺陷回归
  REPO5=$(new_repo regress)
  cd "$REPO5" || exit 1
  printf 'int f(void){ BADMARK; }\n' > src/a.c; git add -A >/dev/null
  git commit -qm "v1.0" >/dev/null; git tag v1.0
  printf 'int f(void){ FIXED; }\n' > src/a.c; git commit -qam "v1.1" >/dev/null; git tag v1.1
  printf 'int f(void){ BADMARK; int regressed; }\n' > src/a.c; git commit -qam "v1.2" >/dev/null; git tag v1.2
  OUT=$(bash "$S/version_bisect.sh" "$REPO5" v1.0 v1.2 --run-cmd 'grep -q BADMARK src/a.c' 2>&1)
  assert_contains "$OUT" "ATTRIBUTION_STATUS=REGRESSION" "BAD→GOOD→BAD 标记回归"
  assert_contains "$OUT" "REGRESSION=yes" "回归标记为 yes"
  assert_contains "$OUT" "REGRESSION_VERSIONS=v1.2" "列出回归版本"
  assert_not_contains "$OUT" "FIX_VERSION=v1.1" "回归时不输出唯一 FIX_VERSION"
  assert_contains "$OUT" "EARLIEST_VERIFIED_GOOD=v1.1" "仍报告最早已验证 GOOD"
  assert_contains "$OUT" "LAST_VERIFIED_BAD=v1.2" "报告最后已验证 BAD"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 47：跨文件取证补充 —— 头文件修复、构建配置修复、revert
# ============================================================================
if scenario "forensics_header_build_revert"; then
  # ① 头文件补宏定义
  REPO=$(new_repo hdr)
  cd "$REPO" || exit 1
  printf '#include "foo.h"\nint f(void){ return FOO_MACRO; }\n' > src/a.c
  printf '/* header */\n' > include/foo.h
  git add -A >/dev/null; git commit -qm "v1.0" >/dev/null; git tag v1.0
  printf '/* header */\n#define FOO_MACRO 1\n' > include/foo.h
  git commit -qam "fix: define FOO_MACRO in header" >/dev/null; git tag v2.0
  HFIX=$(git rev-parse HEAD)
  OUT=$(bash "$S/collect.sh" "$REPO" v1.0 v2.0 --path src/a.c \
        --sym FOO_MACRO --min-weight 1 2>&1)
  assert_candidate "$OUT" "$(short_of "$REPO" "$HFIX")" "头文件修复也能进入候选"
  assert_contains "$OUT" "pickaxe-S[wide]" "头文件修复通过全仓 pickaxe 命中"

  # ② 仅构建文件变化（报错源文件一行未动）
  REPO2=$(new_repo buildfix)
  cd "$REPO2" || exit 1
  printf 'CFLAGS=-DOLD_FLAG\nall:\n\tcc $(CFLAGS) -c src/a.c\n' > Makefile
  printf 'int f(void){ return OLD_FLAG; }\n' > src/a.c
  git add -A >/dev/null; git commit -qm "v1.0" >/dev/null; git tag v1.0
  printf 'CFLAGS=-DNEW_FLAG\nall:\n\tcc $(CFLAGS) -c src/a.c\n' > Makefile
  git commit -qam "build: switch flag in Makefile" >/dev/null; git tag v2.0
  BFIX=$(git rev-parse HEAD)
  OUT=$(bash "$S/collect.sh" "$REPO2" v1.0 v2.0 --path src/a.c --sym OLD_FLAG --min-weight 1 2>&1)
  assert_candidate "$OUT" "$(short_of "$REPO2" "$BFIX")" "构建文件修改也能进入候选"
  assert_contains "$OUT" "build-file:Makefile" "命中构建文件通道"

  # ③ revert 引入（修复被回滚）
  REPO3=$(new_repo revert)
  cd "$REPO3" || exit 1
  printf 'int f(void){ BUG_MARKER; }\n' > src/a.c
  git add -A >/dev/null; git commit -qm "v1.0" >/dev/null; git tag v1.0
  printf 'int f(void){ FIXED_MARKER; }\n' > src/a.c
  git commit -qam "fix: guard bad path" >/dev/null
  git revert --no-edit HEAD >/dev/null 2>&1
  REV=$(git rev-parse HEAD); git tag v2.0
  OUT=$(bash "$S/collect.sh" "$REPO3" v1.0 v2.0 --path src/a.c \
        --sym BUG_MARKER --min-weight 2 2>&1)
  assert_candidate "$OUT" "$(short_of "$REPO3" "$REV")" "revert 提交进入候选"
  assert_contains "$OUT" "grep-revert" "revert 提交被 grep-revert 通道召回"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 48：verify 不污染用户工作区（脏工作树 + 未跟踪文件保持原样）
# ============================================================================
if scenario "verify_preserves_user_worktree"; then
  REPO=$(new_repo userwt)
  cd "$REPO" || exit 1
  printf 'int f(void){ BUG_MARKER; }\n' > src/a.c
  git add -A >/dev/null; git commit -qm "v1.0" >/dev/null; git tag v1.0
  printf 'int f(void){ FIXED_MARKER; }\n' > src/a.c
  git commit -qam "fix" >/dev/null; FIXC=$(git rev-parse HEAD); git tag v2.0

  printf 'int f(void){ FIXED_MARKER; } /* LOCAL_CHANGE */\n' > src/a.c
  printf 'user notes\n' > untracked.txt
  printf 'staged change\n' > staged.txt
  git add staged.txt
  BEFORE_STATUS=$(git status --porcelain)
  BEFORE_FILE=$(cat src/a.c)
  BEFORE_INDEX=$(git diff --cached --name-only)

  OUT=$(bash "$S/verify.sh" "$REPO" "$FIXC" --A v1.0 --B v2.0 --path src/a.c \
        --sym BUG_MARKER --run-cmd 'grep -q BUG_MARKER src/a.c' 2>&1)
  assert_contains "$OUT" "VERIFY|" "verify 正常完成"

  AFTER_STATUS=$(git status --porcelain)
  AFTER_FILE=$(cat src/a.c)
  [ "$BEFORE_STATUS" = "$AFTER_STATUS" ] && ok "verify 后用户工作区状态不变" \
                                         || bad "verify 修改了用户工作区状态"
  [ "$BEFORE_FILE" = "$AFTER_FILE" ] && ok "verify 后用户修改的文件内容不变" \
                                     || bad "verify 覆盖了用户的工作区文件"
  [ -f untracked.txt ] && ok "verify 没有删除用户未跟踪文件" || bad "用户未跟踪文件丢失"
  [ "$(git diff --cached --name-only)" = "$BEFORE_INDEX" ] && ok "verify 没有改动用户暂存区" \
    || bad "verify 改动了用户暂存区"
  WT_N=$(git -C "$REPO" worktree list | wc -l | tr -d ' ')
  [ "$WT_N" = "1" ] && ok "verify 结束后无残留 worktree" || bad "verify 残留 ${WT_N} 个 worktree"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 49：文档契约 —— SKILL.md 精简、渐进式加载、版本号与脚本选项一致
# ============================================================================
if scenario "skill_docs_contract"; then
  SKILLMD="$ROOT/SKILL.md"
  SKILL_LINES=$(wc -l < "$SKILLMD" | tr -d ' ')
  if [ "${SKILL_LINES}" -ge 120 ] && [ "${SKILL_LINES}" -le 240 ]; then
    ok "SKILL.md 行数在精简范围内（${SKILL_LINES}）"
  else
    bad "SKILL.md 行数 ${SKILL_LINES} 超出 120-240 范围"
  fi
  # 渐进式加载：references 下的文件存在，且 SKILL.md 只按需引用它们
  for ref in repository-acquisition.md git-forensics.md candidate-triage.md \
             version-attribution.md verification.md analysis-report.md; do
    [ -f "$ROOT/references/$ref" ] && ok "reference 存在：${ref}" || bad "reference 缺失：${ref}"
  done
  assert_contains "$(cat "$SKILLMD")" "references/version-attribution.md" "SKILL.md 引用 version-attribution"
  assert_contains "$(cat "$SKILLMD")" "references/verification.md" "SKILL.md 引用 verification"
  assert_contains "$(cat "$SKILLMD")" "references/git-forensics.md" "SKILL.md 引用 git-forensics"
  assert_contains "$(cat "$SKILLMD")" "references/candidate-triage.md" "SKILL.md 引用 candidate-triage"
  assert_contains "$(cat "$SKILLMD")" "references/repository-acquisition.md" "SKILL.md 引用 repository-acquisition"
  assert_contains "$(cat "$SKILLMD")" "references/analysis-report.md" "SKILL.md 引用 analysis-report"

  # 新机器可读字段必须在 SKILL.md 与 version-attribution reference 中说明
  for tok in ATTRIBUTION_STATUS EARLIEST_VERIFIED_GOOD LAST_VERIFIED_BAD UNKNOWN_GAP; do
    assert_contains "$(cat "$SKILLMD")" "$tok" "SKILL.md 记录了字段 ${tok}"
    assert_contains "$(cat "$ROOT/references/version-attribution.md")" "$tok" "version-attribution 记录了 ${tok}"
  done
  assert_contains "$(cat "$SKILLMD")" "VERIFIED_GOOD" "SKILL.md 说明 VERIFIED_* 状态"

  # README / plugin / package 版本号一致
  PKGV=$(grep -oE '"version"[[:space:]]*:[[:space:]]*"[^"]+"' "$ROOT/package.json" | head -1 | sed 's/.*"\([^"]*\)"$/\1/')
  PLGV=$(grep -oE '"version"[[:space:]]*:[[:space:]]*"[^"]+"' "$ROOT/.claude-plugin/plugin.json" | head -1 | sed 's/.*"\([^"]*\)"$/\1/')
  [ "$PKGV" = "$PLGV" ] && ok "package.json 与 plugin.json 版本一致（${PKGV}）" \
                        || bad "package.json (${PKGV}) 与 plugin.json (${PLGV}) 版本不一致"
  grep -q "version-${PKGV}-blue" "$ROOT/README.md" \
    && ok "README 徽章版本与 package.json 一致" || bad "README 徽章版本与 package.json 不一致"
  grep -q "version-${PKGV}-blue" "$ROOT/README_EN.md" \
    && ok "README_EN 徽章版本与 package.json 一致" || bad "README_EN 徽章版本与 package.json 不一致"

  # 文档的 Bash 最低版本表述一致（CI 覆盖 bash 3.2）
  if grep -q 'bash` 4+' "$ROOT/README.md" "$ROOT/README_EN.md" 2>/dev/null; then
    bad "README 仍声明 bash 4+（与 bash 3.2 支持声明冲突）"
  else
    ok "README 不再声明矛盾的 bash 4+ 最低版本"
  fi

  # SKILL.md 提到的关键参数必须真实存在于脚本
  assert_contains "$(cat "$S/version_bisect.sh")" "--all-versions" "version_bisect.sh 存在 --all-versions"
  assert_contains "$(cat "$S/version_bisect.sh")" "--timeout" "version_bisect.sh 存在 --timeout"
  assert_contains "$(cat "$S/report.sh")" "--report" "report.sh 存在 --report"
  assert_contains "$(cat "$S/anchor.sh")" "--limit" "anchor.sh 存在 --limit"
  assert_contains "$(cat "$S/collect.sh")" "--min-weight" "collect.sh 存在 --min-weight"
mark_done
fi

# ============================================================================
# 场景 50：自动判据只能报告变化，不能证明修复（日志/注释/格式/重构/跨文件）
# ============================================================================
if scenario "auto_criterion_heuristic_cases"; then
  REPO=$(new_repo autoheuristic)
  cd "$REPO" || exit 1
  printf 'int f(void){ BUG_MARK; return 1; }\n' > src/a.c
  git add -A >/dev/null; git commit -qm v1 >/dev/null; git tag v1.0
  printf 'int f(void){ log_debug("x"); BUG_MARK; return 1; }\n' > src/a.c
  git commit -qam "only add log" >/dev/null; git tag v1.1
  printf 'int f(void){ /* comment */ log_debug("x"); BUG_MARK; return 1; }\n' > src/a.c
  git commit -qam "only add comment" >/dev/null; git tag v1.2
  printf 'int f(void) {   /* comment */ log_debug("x"); BUG_MARK;   return 1; }\n' > src/a.c
  git commit -qam "only reformat" >/dev/null; git tag v1.3
  printf 'int g(void){ int tmp = 1; /* comment */ log_debug("x"); BUG_MARK; return tmp; }\n' > src/a.c
  git commit -qam "refactor but bug remains" >/dev/null; git tag v1.4
  printf 'int f(void){ return 0; }\n' > src/a.c
  git commit -qam "real fix" >/dev/null; git tag v1.5

  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0 v1.5 --path src/a.c 2>&1)
  assert_contains "$OUT" "v1.0=UNKNOWN,v1.1=UNKNOWN,v1.2=UNKNOWN,v1.3=UNKNOWN,v1.4=UNKNOWN,v1.5=UNKNOWN," \
    "自动判据下所有版本都不是 VERIFIED_GOOD/BAD"
  assert_contains "$OUT" "AUTO_TABLE=v1.0=UNCHANGED,v1.1=CHANGED,v1.2=CHANGED,v1.3=CHANGED,v1.4=CHANGED,v1.5=CHANGED," \
    "日志/注释/格式/重构/修复都只报告 CHANGED"
  assert_contains "$OUT" "ATTRIBUTION_STATUS=HEURISTIC_ONLY" "仅代码变化时归因为 HEURISTIC_ONLY"
  assert_not_contains "$OUT" "FIX_VERSION=v1.5" "自动判据没有把真实修复之外的 CHANGED 当成确定修复"
  if printf '%s\n' "$OUT" | grep -qx 'FIX_VERSION='; then
    ok "自动判据不输出 FIX_VERSION（包括真实修复）"
  else
    bad "自动判据在只有代码变化时输出了 FIX_VERSION"
  fi

  # 同一历史改用显式判据：日志/注释/格式/重构后缺陷仍在，直到 v1.5 才消失
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0 v1.5 --path src/a.c --contains 'BUG_MARK' 2>&1)
  assert_contains "$OUT" "v1.1=VERIFIED_BAD" "显式判据：只加日志仍为 BAD"
  assert_contains "$OUT" "v1.2=VERIFIED_BAD" "显式判据：只加注释仍为 BAD"
  assert_contains "$OUT" "v1.3=VERIFIED_BAD" "显式判据：只改格式仍为 BAD"
  assert_contains "$OUT" "v1.4=VERIFIED_BAD" "显式判据：重构后仍为 BAD"
  assert_contains "$OUT" "v1.5=VERIFIED_GOOD" "显式判据：真正修复才为 GOOD"
  assert_contains "$OUT" "FIX_VERSION=v1.5" "显式判据定位到真正修复版本"

  # 代码未变化但其他文件修复：自动判据不能下结论，显式多路径判据可以
  REPO2=$(new_repo autofile)
  cd "$REPO2" || exit 1
  printf 'int a(void){ return 1; }\n' > src/a.c
  printf 'int b(void){ return BUG_MARK; }\n' > src/b.c
  git add -A >/dev/null; git commit -qm v1 >/dev/null; git tag v1.0
  printf 'int b(void){ return 0; }\n' > src/b.c
  git commit -qam "fix in other file" >/dev/null; git tag v1.1
  OUT=$(bash "$S/version_bisect.sh" "$REPO2" v1.0 v1.1 --path src/a.c 2>&1)
  assert_contains "$OUT" "AUTO_TABLE=v1.0=UNCHANGED,v1.1=UNCHANGED," "路径未变化时自动比较为 UNCHANGED"
  assert_contains "$OUT" "ATTRIBUTION_STATUS=HEURISTIC_ONLY" "跨文件修复时自动判据仍不能确定"
  if printf '%s\n' "$OUT" | grep -qx 'FIX_VERSION='; then
    ok "路径未变化时自动判据不输出 FIX_VERSION"
  else
    bad "路径未变化时自动判据输出了 FIX_VERSION"
  fi
  OUT=$(bash "$S/version_bisect.sh" "$REPO2" v1.0 v1.1 --path src/a.c --path src/b.c \
        --contains 'BUG_MARK' 2>&1)
  assert_contains "$OUT" "FIX_VERSION=v1.1" "显式多路径判据发现跨文件修复"

  # 无法确定缺陷是否消失：判据返回 125 时保持 UNKNOWN
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0 v1.5 --run-cmd 'exit 125' 2>&1)
  assert_contains "$OUT" "v1.0=UNKNOWN" "判据 125：版本为 UNKNOWN"
  assert_contains "$OUT" "ATTRIBUTION_STATUS=NO_VERIFIED_GOOD" "判据 125：没有 VERIFIED_GOOD"
  if printf '%s\n' "$OUT" | grep -qx 'FIX_VERSION='; then
    ok "判据 125：不输出 FIX_VERSION"
  else
    bad "判据 125：输出了 FIX_VERSION"
  fi
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 51：多路径自动判据各自使用独立基线（不能跨文件比较）
# ============================================================================
if scenario "auto_criterion_multipath_independent"; then
  REPO=$(new_repo automulti)
  cd "$REPO" || exit 1
  printf 'int a(void){ return BUG_A; }\n' > src/a.c
  printf 'int b(void){ return BUG_B; }\n' > src/b.c
  git add -A >/dev/null; git commit -qm v1 >/dev/null; git tag v1.0
  printf 'int a(void){ log_debug("a"); return BUG_A; }\n' > src/a.c
  git commit -qam "a changed only" >/dev/null; git tag v1.1
  printf 'int a(void){ return 0; }\n' > src/a.c
  git commit -qam "a fixed" >/dev/null; git tag v1.2
  printf 'int b(void){ return 0; }\n' > src/b.c
  git commit -qam "b fixed" >/dev/null; git tag v1.3
  git mv src/b.c src/c.c
  git commit -qm "rename b.c" >/dev/null; git tag v1.4

  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0 v1.4 --path src/a.c --path src/b.c 2>&1)
  assert_contains "$OUT" "src/a.c=CHANGED; src/b.c=UNCHANGED" "a.c 变化、b.c 未变分别判定（独立基线）"
  assert_contains "$OUT" "src/a.c=CHANGED; src/b.c=CHANGED" "两个路径都变化时分别报告 CHANGED"
  assert_contains "$OUT" "src/a.c=UNCHANGED; src/b.c=UNCHANGED" "v1.0 两路径均未变化"
  assert_contains "$OUT" "AUTO_TABLE=v1.0=UNCHANGED,v1.1=CHANGED,v1.2=CHANGED,v1.3=CHANGED,v1.4=UNKNOWN," \
    "任一路径不可读时自动比较汇总为 UNKNOWN"
  assert_contains "$OUT" "src/b.c=UNKNOWN" "重命名路径明确标为 UNKNOWN"
  assert_not_contains "$OUT" "FIX_VERSION=v1.3" "多路径自动比较不输出修复版本"

  # 每个路径独立行范围：仅比较第 1 行时，第 2 行改动不应显示 CHANGED
  REPO2=$(new_repo autorange)
  cd "$REPO2" || exit 1
  printf 'int a(void)\n{ return 1; }\n' > src/a.c
  printf 'int b(void)\n{ return 2; }\n' > src/b.c
  git add -A >/dev/null; git commit -qm v1 >/dev/null; git tag v1.0
  printf 'int a(void)\n{ return 0; }\n' > src/a.c
  printf 'int b(void)\n{ return 0; }\n' > src/b.c
  git commit -qam v2 >/dev/null; git tag v1.1
  OUT=$(bash "$S/version_bisect.sh" "$REPO2" v1.0 v1.1 --path src/a.c --path src/b.c \
        --range-path src/a.c=1,1 --range-path src/b.c=1,1 2>&1)
  assert_contains "$OUT" "AUTO_TABLE=v1.0=UNCHANGED,v1.1=UNCHANGED," "--range-path 对每个路径独立生效"
  OUT=$(bash "$S/version_bisect.sh" "$REPO2" v1.0 v1.1 --path src/a.c --path src/b.c 2>&1)
  assert_contains "$OUT" "AUTO_TABLE=v1.0=UNCHANGED,v1.1=CHANGED," "未限范围时检测到文件变化"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 52：--missing 与路径绑定语义
# ============================================================================
if scenario "missing_path_binding"; then
  REPO=$(new_repo missingbind)
  cd "$REPO" || exit 1
  printf 'int a(void){return 1;}\n' > src/a.c
  printf '#define BASE 1\n' > include/foo.h
  git add -A >/dev/null; git commit -qm v1 >/dev/null; git tag v1.0
  printf 'int a(void){ GA; return 1; }\n' > src/a.c
  git commit -qam "add GA in a.c" >/dev/null; git tag v1.1
  printf '#define BASE 1\n#define FOO_MACRO 1\n' > include/foo.h
  git commit -qam "add FOO_MACRO in foo.h" >/dev/null; git tag v1.2

  # 旧全局 --missing：只要求任一候选路径出现，不能要求 a.c 也出现 FOO_MACRO
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0 v1.2 --path src/a.c --path include/foo.h \
        --missing FOO_MACRO 2>&1)
  assert_contains "$OUT" "v1.1=VERIFIED_BAD" "全局 --missing：未出现时判 BAD"
  assert_contains "$OUT" "v1.2=VERIFIED_GOOD" "全局 --missing：任一候选路径出现即满足"
  assert_contains "$OUT" "FIX_VERSION=v1.2" "全局 --missing 不再误要求所有路径都出现"

  # 不同路径分别绑定不同 missing，AND 汇总
  OUT=$(bash "$S/version_bisect.sh" "$REPO" v1.0 v1.2 --path src/a.c --path include/foo.h \
        --missing-path src/a.c=GA --missing-path include/foo.h=FOO_MACRO 2>&1)
  assert_contains "$OUT" "v1.1=VERIFIED_BAD" "绑定多路径 missing：只满足一个仍为 BAD"
  assert_contains "$OUT" "include/foo.h 尚缺 'FOO_MACRO'" "BAD 原因指出缺失判据与路径"
  assert_contains "$OUT" "v1.2=VERIFIED_GOOD" "绑定多路径 missing：全部满足才 GOOD"
  assert_contains "$OUT" "FIX_VERSION=v1.2" "绑定多路径 missing 定位修复版本"

  # 同一 missing 只应在指定路径检查（另一个文件里有也不算满足）
  REPO2=$(new_repo missingonly)
  cd "$REPO2" || exit 1
  printf 'int a(void){return 1;}\n' > src/a.c
  printf '#define BASE 1\n' > include/foo.h
  git add -A >/dev/null; git commit -qm v1 >/dev/null; git tag v1.0
  printf 'int a(void){ FOO_MACRO; return 1; }\n' > src/a.c
  git commit -qam "FOO in a.c only" >/dev/null; git tag v1.1
  printf '#define BASE 1\n#define FOO_MACRO 1\n' > include/foo.h
  git commit -qam "FOO in foo.h only" >/dev/null; git tag v1.2
  printf '#define BASE 1\n#define FOO_MACRO 1\n#define BAR 1\n' > include/foo.h
  git commit -qam "add BAR in foo.h" >/dev/null; git tag v1.3
  OUT=$(bash "$S/version_bisect.sh" "$REPO2" v1.0 v1.3 --path src/a.c \
        --missing-path include/foo.h=FOO_MACRO --missing-path include/foo.h=BAR 2>&1)
  assert_contains "$OUT" "v1.1=VERIFIED_BAD" "绑定 missing 只检查指定路径（a.c 中的 FOO 不满足 foo.h 判据）"
  assert_contains "$OUT" "v1.2=VERIFIED_BAD" "同一路径多个 missing 按 AND 语义（缺 BAR 仍 BAD）"
  assert_contains "$OUT" "v1.3=VERIFIED_GOOD" "同一路径多个 missing 全部满足才 GOOD"
  assert_contains "$OUT" "FIX_VERSION=v1.3" "绑定多个 missing 定位修复版本"

  OUT=$(bash "$S/version_bisect.sh" "$REPO2" v1.0 v1.2 --path src/a.c \
        --missing-path include/foo.h=FOO_MACRO --missing-path include/foo.h=BAR 2>&1)
  if printf '%s\n' "$OUT" | grep -qx 'FIX_VERSION='; then
    ok "缺少绑定路径判据时不输出 FIX_VERSION"
  else
    bad "缺少绑定路径判据时输出了 FIX_VERSION"
  fi

  # 判据在坏版本的指定路径中已存在/不存在 → 无效判据报错
  OUT=$(bash "$S/version_bisect.sh" "$REPO2" v1.0 v1.2 --path include/foo.h \
        --missing-path include/foo.h=BASE 2>&1); RC=$?
  [ "$RC" -ne 0 ] && ok "绑定 missing 内容在坏版本已存在时报错" || bad "无效绑定 missing 被静默接受"
  assert_contains "$OUT" "已存在" "无效绑定 missing 说明原因"
  OUT=$(bash "$S/version_bisect.sh" "$REPO2" v1.0 v1.2 --path include/foo.h \
        --contains-path include/foo.h=FOO_MACRO 2>&1); RC=$?
  [ "$RC" -ne 0 ] && ok "绑定 contains 内容在坏版本不存在时报错" || bad "无效绑定 contains 被静默接受"

  # 部分 GOOD / 部分 UNKNOWN：绑定路径被重命名后不能把仅满足的判据当成全部 GOOD
  REPO3=$(new_repo missingunk)
  cd "$REPO3" || exit 1
  printf 'int a(void){ BUG_A; }\n' > src/a.c
  printf '#define BASE 1\n' > include/foo.h
  git add -A >/dev/null; git commit -qm v1 >/dev/null; git tag v1.0
  git mv src/a.c src/c.c
  printf '#define BASE 1\n#define FIXED 1\n' > include/foo.h
  git commit -qam "rename a.c and add FIXED" >/dev/null; git tag v1.1
  OUT=$(bash "$S/version_bisect.sh" "$REPO3" v1.0 v1.1 --path src/a.c --path include/foo.h \
        --contains-path src/a.c=BUG_A --missing-path include/foo.h=FIXED 2>&1)
  assert_contains "$OUT" "v1.0=VERIFIED_BAD" "边界场景：坏版本判 BAD"
  assert_contains "$OUT" "v1.1=UNKNOWN" "部分 GOOD + 部分路径不可读 → UNKNOWN"
  assert_not_contains "$OUT" "FIX_VERSION=v1.1" "部分 UNKNOWN 时不输出 FIX_VERSION"

  # 多个路径分别绑定不同 --contains-path / --sym-path（pytest 不同缺陷条件）
  REPO4=$(new_repo containsbind)
  cd "$REPO4" || exit 1
  printf 'int a(void){ BUG_A; }\n' > src/a.c
  printf '#define BUG_H 1\n' > include/foo.h
  printf 'int b(void){ OK_B; }\n' > src/b.c
  git add -A >/dev/null; git commit -qm v1 >/dev/null; git tag v1.0
  printf 'int a(void){ return 0; }\n' > src/a.c
  git commit -qam "fix a.c" >/dev/null; git tag v1.1
  printf '#define OK_H 1\n' > include/foo.h
  git commit -qam "fix foo.h" >/dev/null; git tag v1.2
  OUT=$(bash "$S/version_bisect.sh" "$REPO4" v1.0 v1.2 \
        --contains-path src/a.c=BUG_A --contains-path include/foo.h=BUG_H 2>&1)
  assert_contains "$OUT" "v1.0=VERIFIED_BAD" "contains-path 多路径：坏版本为 BAD"
  assert_contains "$OUT" "v1.1=VERIFIED_BAD" "contains-path 多路径：仅一个路径满足仍为 BAD"
  assert_contains "$OUT" "v1.2=VERIFIED_GOOD" "contains-path 多路径：全部满足才 GOOD"
  assert_contains "$OUT" "FIX_VERSION=v1.2" "contains-path 多路径定位修复版本"
  OUT=$(bash "$S/version_bisect.sh" "$REPO4" v1.0 v1.2 \
        --sym-path src/a.c=BUG_A --sym-path include/foo.h=BUG_H 2>&1)
  assert_contains "$OUT" "v1.1=VERIFIED_BAD" "sym-path 多路径：仅一个符号消失仍为 BAD"
  assert_contains "$OUT" "FIX_VERSION=v1.2" "sym-path 多路径定位修复版本"
  OUT=$(bash "$S/version_bisect.sh" "$REPO4" v1.0 v1.2 \
        --contains-path src/a.c=BUG_A --run-cmd 'true' 2>&1); RC=$?
  [ "$RC" -ne 0 ] && ok "路径绑定判据与 --run-cmd 混用报错" || bad "路径绑定判据与 --run-cmd 混用被接受"
  assert_contains "$OUT" "不能与" "混用报错说明原因"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 53：merge commit 反向验证的 mainline 处理
# ============================================================================
if scenario "merge_revert_mainline"; then
  REPO=$(new_repo mergerevert)
  cd "$REPO" || exit 1
  printf 'int f(void){ BUG_MARKER; }\n' > src/a.c
  printf 'int b(void){ return 1; }\n' > src/b.c
  git add -A >/dev/null; git commit -qm v1 >/dev/null; git tag v1.0
  git checkout -q -b topic
  printf 'int f(void){ FIXED_MARKER; }\n' > src/a.c
  git commit -qam "fix on topic" >/dev/null; TOPIC_FIX=$(git rev-parse HEAD)
  git checkout -q main
  git merge -q --no-ff topic -m "Merge topic" >/dev/null; MC=$(git rev-parse HEAD); git tag v2.0

  OUT=$(bash "$S/verify.sh" "$REPO" "$MC" --A v1.0 --B v2.0 --path src/a.c \
        --sym BUG_MARKER --run-cmd 'grep -q BUG_MARKER src/a.c' 2>&1)
  assert_contains "$OUT" "2 个父提交" "识别双父 merge commit"
  assert_contains "$OUT" "revert 使用 -m 1" "merge commit 默认使用 mainline 1"
  assert_contains "$OUT" "C=pass" "merge commit 方法 C 反向验证通过"
  WT_N=$(git -C "$REPO" worktree list | wc -l | tr -d ' ')
  [ "$WT_N" = "1" ] && ok "merge 验证结束无残留 worktree" || bad "merge 验证残留 ${WT_N} 个 worktree"

  OUT=$(bash "$S/verify.sh" "$REPO" "$MC" --A v1.0 --B v2.0 --path src/a.c \
        --sym BUG_MARKER --mainline 1 --no-run 2>&1)
  assert_contains "$OUT" "C=pass" "显式 --mainline 1 反向验证通过"

  OUT=$(bash "$S/verify.sh" "$REPO" "$MC" --A v1.0 --B v2.0 --path src/a.c \
        --sym BUG_MARKER --mainline 9 --no-run 2>&1)
  assert_contains "$OUT" "C=inconclusive(mainline 9 超出父提交数 2)" "越界 mainline 判为 inconclusive"
  assert_not_contains "$OUT" "C=pass" "越界 mainline 不报告验证通过"

  OUT=$(bash "$S/verify.sh" "$REPO" "$TOPIC_FIX" --A v1.0 --B v2.0 --path src/a.c \
        --mainline 1 --no-run 2>&1); RC=$?
  [ "$RC" -ne 0 ] && ok "普通提交显式 --mainline 报错" || bad "普通提交接受 --mainline"

  # revert 冲突：不能把冲突解释为“候选不是修复”
  printf 'int f(void){ FIXED_MARKER_2; }\n' > src/a.c
  git commit -qam "later conflicting edit" >/dev/null; git tag v2.1
  OUT=$(bash "$S/verify.sh" "$REPO" "$MC" --A v1.0 --B v2.1 --path src/a.c \
        --sym BUG_MARKER --no-run 2>&1)
  assert_contains "$OUT" "revert 未能干净应用" "merge revert 冲突被如实报告"
  assert_contains "$OUT" "C=inconclusive(revert 未干净应用)" "revert 冲突判为 inconclusive"
  assert_not_contains "$OUT" "C=pass" "revert 冲突不报告通过"

  # 候选不是修复版本的祖先：方法 C 不得声称通过
  OUT=$(bash "$S/verify.sh" "$REPO" "$TOPIC_FIX" --A v1.0 --B v1.0 --path src/a.c \
        --sym BUG_MARKER --no-run 2>&1)
  assert_contains "$OUT" "C=n/a(候选非修复版本祖先)" "非祖先候选的方法 C 为 n/a"
  assert_not_contains "$OUT" "C=pass" "非祖先候选不报告反向验证通过"

  # 多父 merge（octopus，3 个父提交）
  REPO2=$(new_repo mergeoct)
  cd "$REPO2" || exit 1
  printf 'int f(void){ BUG_MARKER; }\n' > src/a.c
  printf 'int b(void){ return 1; }\n' > src/b.c
  printf 'int c(void){ return 1; }\n' > src/c.c
  git add -A >/dev/null; git commit -qm v1 >/dev/null; git tag v1.0
  git checkout -q -b t1
  printf 'int f(void){ FIXED_MARKER; }\n' > src/a.c
  git commit -qam "fix a on t1" >/dev/null
  git checkout -q main
  git checkout -q -b t2
  printf 'int b(void){ return 2; }\n' > src/b.c
  git commit -qam "change b on t2" >/dev/null
  git checkout -q main
  git merge -q --no-ff -m "octopus merge t1 t2" t1 t2 >/dev/null
  MC3=$(git rev-parse HEAD); git tag v2.0
  PCR=$(git rev-list --parents -n 1 "$MC3" | awk '{print NF-1}')
  [ "$PCR" = "3" ] && ok "fixture 生成 3 父 merge commit" || info "octopus merge 父提交数=${PCR}"
  OUT=$(bash "$S/verify.sh" "$REPO2" "$MC3" --A v1.0 --B v2.0 --path src/a.c \
        --sym BUG_MARKER --mainline 1 --no-run 2>&1)
  assert_contains "$OUT" "3 个父提交" "识别多父 merge commit"
  assert_contains "$OUT" "revert 使用 -m 1" "多父 merge 使用指定 mainline"
  assert_contains "$OUT" "C=pass" "多父 merge 反向验证可执行"
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 54：timeout 实际经过时间、naive sleep 回退、SIGTERM 清理
# ============================================================================
if scenario "timeout_elapsed_and_signal"; then
  td=$(mktemp -d)
  # shellcheck disable=SC1091
  . "$S/lib.sh"

  rc=0
  t0=$(date +%s)
  DR_SLEEP_FRACTIONAL=no
  dr_exec_with_timeout "$td" 'sleep 300' 2 >/dev/null 2>&1 || rc=$?
  t1=$(date +%s)
  elapsed=$((t1 - t0))
  # shellcheck disable=SC2034  # lib.sh 的 dr_sleep_tick 读取
  DR_SLEEP_FRACTIONAL=auto
  [ "$rc" = "124" ] && ok "小数 sleep 不可用：超时仍返回 124" || bad "回退超时返回码错误（rc=${rc}）"
  [ "$DR_EXEC_STATUS" = "timeout" ] && ok "小数 sleep 不可用：状态标记 timeout" \
    || bad "小数 sleep 不可用：状态不是 timeout"
  [ "$elapsed" -ge 2 ] && ok "回退模式实际等待不少于 --timeout（${elapsed}s）" \
    || bad "回退模式过早超时（${elapsed}s < 2s）"
  [ "$elapsed" -le 6 ] && ok "回退模式超时接近设定值而非 5 倍（${elapsed}s，limit=2）" \
    || bad "回退模式超时偏差过大（${elapsed}s，limit=2；旧实现为 10s）"

  # 直接验证正常返回码：0/1/125/42 必须原样透传
  for code in 0 1 125 42; do
    rc=0
    dr_exec_with_timeout "$td" "exit ${code}" 5 >/dev/null 2>&1 || rc=$?
    [ "$rc" = "$code" ] && ok "dr_exec_with_timeout 透传退出码 ${code}" \
      || bad "退出码 ${code} 透传失败（得到 ${rc}）"
  done

  # SIGTERM 中断：终止判据进程组并清理临时 worktree
  REPO=$(new_repo sigclean)
  cd "$REPO" || exit 1
  printf 'int f(void){ BUG_MARKER; }\n' > src/a.c
  git add -A >/dev/null; git commit -qm v1 >/dev/null; git tag v1.0
  printf 'int f(void){ FIXED_MARKER; }\n' > src/a.c
  git commit -qam v2 >/dev/null; git tag v1.1
  PIDFILE="$WORKROOT/sig_child.pid"
  rm -f "$PIDFILE"
  bash "$S/version_bisect.sh" "$REPO" v1.0 v1.1 \
    --run-cmd "echo \$\$ > '$PIDFILE'; sleep 300" --timeout 60 \
    > "$WORKROOT/sig_vb.out" 2>&1 &
  BGPID=$!
  _i=0
  while [ "$_i" -lt 100 ] && [ ! -s "$PIDFILE" ]; do
    sleep 0.1; _i=$((_i + 1))
  done
  if [ -s "$PIDFILE" ]; then
    ok "信号测试：判据子进程已启动"
    CHILD_PID=$(tr -dc '0-9' < "$PIDFILE")
    kill -TERM "$BGPID" 2>/dev/null || true
    _i=0
    while [ "$_i" -lt 50 ] && kill -0 "$BGPID" 2>/dev/null; do
      sleep 0.1; _i=$((_i + 1))
    done
    if kill -0 "$BGPID" 2>/dev/null; then
      bad "SIGTERM 后 version_bisect 仍未退出"
      kill -KILL "$BGPID" 2>/dev/null || true
    else
      ok "SIGTERM 后 version_bisect 退出"
    fi
    wait "$BGPID" 2>/dev/null || true
    sleep 0.5
    if [ -n "$CHILD_PID" ] && kill -0 "$CHILD_PID" 2>/dev/null; then
      bad "SIGTERM 后判据子进程仍存活（${CHILD_PID}）"
      kill -KILL "$CHILD_PID" 2>/dev/null || true
    else
      ok "SIGTERM 后判据进程组已清理"
    fi
  else
    bad "信号测试：判据子进程未启动"
    kill -KILL "$BGPID" 2>/dev/null || true
    wait "$BGPID" 2>/dev/null || true
  fi
  WT_N=$(git -C "$REPO" worktree list | wc -l | tr -d ' ')
  [ "$WT_N" = "1" ] && ok "SIGTERM 后不残留 worktree" || bad "SIGTERM 后残留 ${WT_N} 个 worktree"
  # 信号处理器必须同时覆盖 INT 与 TERM（自动化 TERM 行为已测，INT 在部分平台后台进程不可送达）
  grep -q "trap 'cleanup_version_tmp; exit 130' INT TERM" "$S/version_bisect.sh" \
    && ok "version_bisect trap 同时覆盖 INT 与 TERM" || bad "version_bisect trap 未覆盖 INT/TERM"
  grep -q "trap 'wt_cleanup; exit 130' INT TERM" "$S/verify.sh" \
    && ok "verify trap 同时覆盖 INT 与 TERM" || bad "verify trap 未覆盖 INT/TERM"
  rm -rf "$td" 2>/dev/null || true
  cd "$ROOT" || exit 1
mark_done
fi

# ============================================================================
# 场景 55：CI workflow 契约 + 文档/版本/安全/Bash 契约
# ============================================================================
if scenario "ci_and_doc_contracts"; then
  CI="$ROOT/.github/workflows/ci.yml"
  [ -f "$CI" ] && ok "CI workflow 存在" || bad "CI workflow 缺失"

  # 用纯 awk 提取 node-cli job（不依赖 PyYAML），Windows 上必须显式使用 bash
  NODE_CLI_BLOCK=$(awk '/^  node-cli:/{f=1} f && /^  [a-zA-Z0-9_-]+:/ && !/^  node-cli:/{exit} f{print}' "$CI")
  assert_contains "$NODE_CLI_BLOCK" "os: [ubuntu-latest, macos-latest, windows-latest]" \
    "node-cli job 覆盖三平台"
  assert_contains "$NODE_CLI_BLOCK" "shell: bash" "node-cli job 显式使用 bash（Windows 默认是 pwsh）"
  assert_contains "$NODE_CLI_BLOCK" "node bin/cli.js uninstall" "node-cli job 覆盖卸载契约"
  ENGINES_BLOCK=$(awk '/^  engines:/{f=1} f && /^  [a-zA-Z0-9_-]+:/ && !/^  engines:/{exit} f{print}' "$CI")
  assert_contains "$ENGINES_BLOCK" "node-version: '16.7.0'" "engines job 覆盖最低 Node 版本"
  assert_contains "$ENGINES_BLOCK" "node --check bin/cli.js" "engines job 校验 CLI 语法"
  # YAML 1.1 解析器会把未加引号的 on 当布尔值；quoted "on" 对所有解析器都稳定
  grep -q '^"on":' "$CI" && ok "CI workflow 的 on 键加引号避免 YAML 1.1 歧义" \
    || bad "CI workflow 的 on 键未加引号"

  # 安装测试的假 HOME 里必须至少有一个已安装 harness：默认 auto 探测在空 HOME 下
  # 找不到任何 harness，install 直接返回，后续 test -f 必然失败。
  HARNESS_MKDIRS=$(grep -cE '^[[:space:]]*mkdir -p "\$HOME/\.claude"[[:space:]]*$' "$CI" || true)
  [ "$HARNESS_MKDIRS" -ge 2 ] && ok "CI 的 Node 安装测试先创建 .claude 模拟已安装 harness" \
    || bad "CI 的 Node 安装测试未创建 .claude 模拟已安装 harness（找到 ${HARNESS_MKDIRS} 处）"

  # 版本号：以实际 package.json 为基准，plugin / README / install.ps1 全部一致
  PKGV=$(grep -oE '"version"[[:space:]]*:[[:space:]]*"[^"]+"' "$ROOT/package.json" | head -1 | sed 's/.*"\([^"]*\)"$/\1/')
  PLGV=$(grep -oE '"version"[[:space:]]*:[[:space:]]*"[^"]+"' "$ROOT/.claude-plugin/plugin.json" | head -1 | sed 's/.*"\([^"]*\)"$/\1/')
  [ "$PKGV" = "$PLGV" ] && ok "package.json 与 plugin.json 版本一致（${PKGV}）" \
    || bad "版本不一致：package=${PKGV} plugin=${PLGV}"
  grep -q "version-${PKGV}-blue" "$ROOT/README.md" && ok "README 版本徽章一致" \
    || bad "README 版本徽章不一致"
  grep -q "version-${PKGV}-blue" "$ROOT/README_EN.md" && ok "README_EN 版本徽章一致" \
    || bad "README_EN 版本徽章不一致"
  INSTV=$(grep -oE "version[[:space:]]*=[[:space:]]*'[^']+'" "$ROOT/install.ps1" | head -1 | sed "s/.*'\\(.*\\)'/\\1/")
  [ "$INSTV" = "$PKGV" ] && ok "install.ps1 安装元数据版本一致（${INSTV}）" \
    || bad "install.ps1 元数据版本不一致（${INSTV} vs ${PKGV}）"

  # 断言数基准由套件末尾统一校验（见 test/assertion-count.txt），这里不再解析
  # CHANGELOG 散文里的数字，避免文档更新遗漏阻断代码回归测试。

  # Bash 最低版本表述：不能在任何脚本/主要文档里声称 bash 4+
  if grep -rnE 'bash 4\+|Bash 4\+|bash4\+|Bash >= ?4' "$ROOT/scripts" "$ROOT/bin" \
       "$ROOT/SKILL.md" "$ROOT/README.md" "$ROOT/README_EN.md" "$ROOT/references" 2>/dev/null \
       | grep -v '不使用 Bash 4' | grep -q .; then
    bad "仍有 bash 4+ 最低版本声明"
  else
    ok "脚本与文档不再声明 bash 4+ 最低版本"
  fi
  grep -q 'bash 3.2' "$ROOT/scripts/lib.sh" && ok "lib.sh 标注 bash 3.2+ 兼容" \
    || bad "lib.sh 未标注 bash 3.2+ 兼容"

  # 安全边界：不得再出现绝对化零网络/零外发表述；必须有非系统级隔离说明
  if grep -rnE '强制不联网|确保整个取证过程零外发|强制零网络|禁用一切网络访问' \
       "$ROOT/scripts" "$ROOT/README.md" "$ROOT/README_EN.md" "$ROOT/SECURITY.md" \
       "$ROOT/SKILL.md" "$ROOT/references" 2>/dev/null | grep -q .; then
    bad "仍有夸大的离线/零网络表述"
  else
    ok "未发现夸大的零网络/零外发表述"
  fi
  assert_contains "$(cat "$ROOT/scripts/acquire.sh")" "不是操作系统级网络隔离" "acquire.sh 注明不是系统级隔离"
  assert_contains "$(cat "$ROOT/SECURITY.md")" "--run-cmd" "SECURITY 说明 --run-cmd 边界"
  assert_contains "$(cat "$ROOT/SECURITY.md")" "不是安全沙箱" "SECURITY 说明 worktree 不是沙箱"

  # Skill 输入契约：出错代码路径不是必需，且有缺失时的发现路径
  SKILL_TEXT=$(cat "$ROOT/SKILL.md")
  assert_contains "$SKILL_TEXT" "出错代码路径 | 建议（非必需）" "SKILL 将出错代码路径标为建议"
  assert_contains "$SKILL_TEXT" "pickaxe" "SKILL 说明无路径时用符号搜索/pickaxe 定位"
  assert_contains "$SKILL_TEXT" "HEURISTIC_ONLY" "SKILL 说明自动判据的 HEURISTIC_ONLY 状态"
  assert_contains "$SKILL_TEXT" "--missing-path" "SKILL 说明路径绑定判据"
  assert_contains "$(cat "$ROOT/README.md")" "| 问题代码路径 | 建议 |" "README 将代码路径标为建议"
  assert_contains "$(cat "$ROOT/README_EN.md")" "| Offending code path | recommended |" "README_EN 将代码路径标为建议"
  cd "$ROOT" || exit 1
mark_done
fi


# ============================================================================
# 断言数基准校验（必须在所有场景跑完之后）
#
# 断言数必须与真实通过数一致 ——
# 少写会被当成"测试变少了"，多写会被当成"测试全过了"。
# 用独立文件 test/assertion-count.txt 记录基准值：
# 新增/删除断言时同步更新它（并建议同步 CHANGELOG / CONTRIBUTING 里的说明）。
# 不在回归套件里解析 CHANGELOG 散文，避免文档更新遗漏阻断代码回归测试。
#
# 基准记录的是**这条断言自己之前**的通过数（$PASS 在此刻的值），
# 而不是包含它的总数 —— 否则这条断言会改变它自己要比较的数字，
# 永远收敛不了（写 177 → 变成 178 → 写 178 → 变成 177，来回振荡）。
# ============================================================================
BASE="$ROOT/test/assertion-count.txt"
if [ -f "$BASE" ]; then
  EXPECTED=$(tr -d ' \t\r\n' < "$BASE")
  if [ -n "$EXPECTED" ] && [ "$EXPECTED" = "$PASS" ]; then
    PASS=$((PASS+1)); printf '  %s✓%s 断言数与基准一致（%s）\n' "$GREEN" "$OFF" "$PASS"
  else
    FAIL=$((FAIL+1))
    printf '  %s✗%s 断言数与基准不一致：基准 %s，实际 %s —— 更新 test/assertion-count.txt\n' \
      "$RED" "$OFF" "$EXPECTED" "$PASS"
  fi
else
  FAIL=$((FAIL+1))
  printf '  %s✗%s 缺少断言数基准文件 test/assertion-count.txt\n' "$RED" "$OFF"
fi

# ============================================================================
printf '\n'
printf '%s────────────────────────────────────────%s\n' "$DIM" "$OFF"
if [ $FAIL -eq 0 ]; then
  printf '%s全部通过%s  (%s 通过, %s 跳过)\n' "$GREEN" "$OFF" "$PASS" "$SKIP"
else
  printf '%s有失败%s  (%s 通过, %s 失败, %s 跳过)\n' "$RED" "$OFF" "$PASS" "$FAIL" "$SKIP"
  printf '失败场景:%s\n' "${FAILED_NAMES:- （无）}"
  # GitHub 单次最多展示 10 条 annotation；再输出一条汇总，确保能拿到全部失败断言。
  _fail_summary="$FAILED_MSGS"
  if [ "${#_fail_summary}" -gt 3000 ]; then
    _fail_summary="${_fail_summary:0:3000}..."
  fi
  printf '::error title=Regression test failures (%s)::%s\n' "$FAIL" "$_fail_summary"
fi
printf '%s────────────────────────────────────────%s\n' "$DIM" "$OFF"
if [ $FAIL -eq 0 ]; then exit 0; else exit 1; fi
