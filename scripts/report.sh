#!/usr/bin/env bash
# report.sh —— 「最新代码上问题仍然存在」时，给出下一步可执行的东西。
#
# 两种仓库，两种出口：
#
#   开源项目 → 一份**可以直接粘贴**的社区 issue 草稿（问题描述、影响版本、
#              复现步骤、判据、期望行为），附上提 issue 的具体路径
#              （GitHub / GitLab / Gitee / 邮件列表）。
#   私有项目 → 一份**修改建议**草稿（可疑代码位置、需要核对的点、
#              建议的修复方向、需要补的回归测试），交给开发人员自己评估。
#
# 边界：
#   * **只生成草稿，不发送任何东西**。没有网络调用、不读凭据、不打开浏览器。
#     用户/开发者确认后再自己粘贴出去。
#   * 修复建议是**基于当前代码形态的分析**，不是已经验证过的补丁。
#     文档里必须明确这一点 —— 否则"建议"会被当成"已经能用的修复"。
#
# 用法：
#   report.sh <repo>                       # 最新版仍未修复时：issue 草稿 / 修改建议
#                                          # （一般不由人直接调用，由 version_bisect.sh 调用）
#   report.sh <repo> --report [选项]       # 生成「完整分析报告」骨架，预填取证资产
#
# --report 选项（让模型只补叙述，不重抄证据）：
#   --issue-ref <ref>      问题版本锚点（同 DR_REPORT_BAD_REF）
#   --fixed-ref <ref>      修复版本锚点（可省略 / -）
#   --candidate <commit>   已验证的修复 commit → 预填版本归属、diffstat
#   --path <file>          涉及路径（可多次）
#   --range <s,e>          报错行范围
#   --error-file <file>    报错原文文件
#   --verify-file <file>   verify.sh 完整输出 → 自动抽取 VERIFY| 行
#   --verify-line <line>   直接提供 VERIFY 行（可多次；同 DR_REPORT_VERIFY_LINES）
#
# 骨架包含 references/analysis-report.md 的五个标准段落 + 附录「取证资产」；
# 锚点卡（anchor.sh）、版本归属（version_attribution）与 VERIFY 行由脚本预填，
# 其余 <…> 占位符留给叙述补充 —— 预填内容不得在叙述中改写或放大。
#
# 通过环境变量传参（避免长命令行把报错原文挤爆，常规草稿模式仍支持）：
#   DR_REPORT_ERROR_FILE   报错原文文件
#   DR_REPORT_PATHS        涉及路径（空格分隔）
#   DR_REPORT_RANGE        报错行范围
#   DR_REPORT_BAD_REF      用户报告的问题版本
#   DR_REPORT_LATEST       被判定的最新代码 commit
#   DR_REPORT_RUN_CMD      判据命令（即复现步骤）
#   DR_REPORT_CRITERIA     判据文本（缺陷特征）
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$HERE/lib.sh"

REPORT_MODE=0
ISSUE_REF_CLI=""; FIXED_REF_CLI=""; CANDIDATE_CLI=""
RANGE_CLI=""; ERRFILE_CLI=""; VERIFY_FILE_CLI=""; VERIFY_LINE_CLI=""
RPATHS=(); POSARGS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --report)        REPORT_MODE=1; shift ;;
    --issue-ref)     ISSUE_REF_CLI="${2:-}"; shift 2 ;;
    --issue-ref=*)   ISSUE_REF_CLI="${1#*=}"; shift ;;
    --fixed-ref)     FIXED_REF_CLI="${2:-}"; shift 2 ;;
    --fixed-ref=*)   FIXED_REF_CLI="${1#*=}"; shift ;;
    --candidate)     CANDIDATE_CLI="${2:-}"; shift 2 ;;
    --candidate=*)   CANDIDATE_CLI="${1#*=}"; shift ;;
    --path)          RPATHS+=("${2:-}"); shift 2 ;;
    --path=*)        RPATHS+=("${1#*=}"); shift ;;
    --range)         RANGE_CLI="${2:-}"; shift 2 ;;
    --range=*)       RANGE_CLI="${1#*=}"; shift ;;
    --error-file)    ERRFILE_CLI="${2:-}"; shift 2 ;;
    --error-file=*)  ERRFILE_CLI="${1#*=}"; shift ;;
    --verify-file)   VERIFY_FILE_CLI="${2:-}"; shift 2 ;;
    --verify-file=*) VERIFY_FILE_CLI="${1#*=}"; shift ;;
    --verify-line)   VERIFY_LINE_CLI="${VERIFY_LINE_CLI}${VERIFY_LINE_CLI:+
}${2:-}"; shift 2 ;;
    --verify-line=*) VERIFY_LINE_CLI="${VERIFY_LINE_CLI}${VERIFY_LINE_CLI:+
}${1#*=}"; shift ;;
    -h|--help)       sed -n '2,30p' "$0"; exit 0 ;;
    --)              shift; while [ $# -gt 0 ]; do POSARGS+=("$1"); shift; done ;;
    -*)              die "未知参数: $1" ;;
    *)               POSARGS+=("$1"); shift ;;
  esac
done

REPO="${POSARGS[0]:-}"
[ -n "$REPO" ] || die "用法: report.sh <repo> [--report ...]"
require_git_repo "$REPO"
REPO=$(cd "$REPO" && pwd)

ERRFILE="${ERRFILE_CLI:-${DR_REPORT_ERROR_FILE:-}}"
PATHS="${DR_REPORT_PATHS:-}"
RANGE="${RANGE_CLI:-${DR_REPORT_RANGE:-}}"
BAD_REF="${ISSUE_REF_CLI:-${DR_REPORT_BAD_REF:-}}"
LATEST="${DR_REPORT_LATEST:-}"
RUNCMD="${DR_REPORT_RUN_CMD:-}"
CRITERIA="${DR_REPORT_CRITERIA:-}"

# ============================================================================
# --report：完整分析报告骨架（预填锚点卡 / 版本归属 / VERIFY 行）
#
# 设计意图：报告模式的取证资产已经由阶段 0–5 的脚本产生，模型不需要
# 也不应该重新誊写它们 —— 誊写正是"把「中」写成确定"的高发环节。
# 脚本把机器可读的结果原样放进骨架与附录，模型只填 <…> 处的叙述。
# ============================================================================
if [ "$REPORT_MODE" = "1" ]; then
  R_ISSUE="$BAD_REF"
  R_FIXED="$FIXED_REF_CLI"
  case "$R_FIXED" in ""|-) R_FIXED="" ;; esac
  R_CAND="$CANDIDATE_CLI"
  R_VERIFY_FILE="$VERIFY_FILE_CLI"

  # 路径：CLI --path 优先；否则取环境变量 DR_REPORT_PATHS（空格分隔）
  RP=()
  if [ "${#RPATHS[@]}" -gt 0 ]; then
    for _p in "${RPATHS[@]}"; do
      [ -n "$_p" ] && RP+=("$_p")
    done
  elif [ -n "$PATHS" ]; then
    for _p in $PATHS; do
      [ -n "$_p" ] && RP+=("$_p")
    done
  fi

  # 仓库名（报告标题/环境信息用；常规草稿模式的同名变量在后面才计算）
  REPO_NAME=$(basename "$(git -C "$REPO" rev-parse --show-toplevel 2>/dev/null || printf '%s' "$REPO")")

  # 报错原文（报告里引用原文，上限放宽到 80 行）
  R_ERRTEXT=""
  if [ -n "$ERRFILE" ] && [ -f "$ERRFILE" ]; then
    R_ERRTEXT=$(head -n 80 "$ERRFILE" 2>/dev/null || true)
  fi

  # --- 候选 commit：元信息 + diffstat + 版本归属 ---------------------------
  CAND_SHA=""; CAND_SHORT=""; CAND_SUBJ=""; CAND_DATE=""; CAND_STAT=""
  CAND_NOTE=""
  ATTRIB_TAG=""; ATTRIB_DATE=""; ATTRIB_PREV=""; ATTRIB_BRANCHES=""
  ATTRIB_LINES=""; ATTRIB_AMBIG="no"
  if [ -n "$R_CAND" ]; then
    if CAND_SHA=$(resolve_ref "$REPO" "$R_CAND" 2>/dev/null); then
      CAND_SHORT=$(short_sha "$REPO" "$CAND_SHA")
      CAND_SUBJ=$(subject_of "$REPO" "$CAND_SHA" || true)
      CAND_DATE=$(date_of "$REPO" "$CAND_SHA" || true)
      CAND_STAT=$(git -C "$REPO" show -m --first-parent --stat --format='' \
        "$CAND_SHA" 2>/dev/null | awk 'NR <= 24' || true)
      version_attribution "$REPO" "$CAND_SHA"
      ATTRIB_TAG="$FIRST_CONTAINING_TAG"; ATTRIB_DATE="$FIRST_CONTAINING_DATE"
      ATTRIB_PREV="$PREVIOUS_TAG"; ATTRIB_BRANCHES="$BRANCHES_CONTAINING"
      ATTRIB_LINES="$RELEASE_LINES"; ATTRIB_AMBIG="$AMBIGUOUS_LINES"
    else
      CAND_NOTE="（--candidate 无法解析：${R_CAND}）"
      CAND_SHA=""
    fi
  fi

  if [ -n "$CAND_SHA" ]; then
    ATTRIB_BLOCK=$(
      if [ "$ATTRIB_AMBIG" = "yes" ]; then
        printf '修复版本   多条发布线（不可跨线比较，逐线结果见下）\n'
      else
        printf '修复版本   %s\n' "${ATTRIB_TAG:-<尚未进入任何发布标签>}"
      fi
      [ -n "$ATTRIB_DATE" ] && [ "$ATTRIB_AMBIG" != "yes" ] && printf '版本日期   %s（tag creatordate）\n' "$ATTRIB_DATE"
      [ -n "$ATTRIB_PREV" ] && [ "$ATTRIB_AMBIG" != "yes" ] && printf '上个版本   %s（仍含此缺陷）\n' "$ATTRIB_PREV"
      if [ "$ATTRIB_AMBIG" = "yes" ]; then
        printf '⚠ 多条发布线包含该修复：\n'
        printf '%s' "$ATTRIB_LINES" | sed 's/^/  /'
      elif [ -n "$ATTRIB_LINES" ]; then
        printf '发布线归属：\n'
        printf '%s' "$ATTRIB_LINES" | sed 's/^/  /'
      fi
      [ -n "$ATTRIB_BRANCHES" ] && printf '包含该修复的分支: %s\n' "$ATTRIB_BRANCHES"
      true
    )
  else
    ATTRIB_BLOCK="（未提供可解析的 --candidate，版本归属未预填）${CAND_NOTE:+ ${CAND_NOTE}}"
  fi

  # --- 锚点卡（anchor.sh 原始输出，截到「范围概览」之前）--------------------
  ANCHOR_BLOCK=""
  if [ -n "$R_ISSUE" ]; then
    if [ "${#RP[@]}" -gt 0 ]; then
      ANCHOR_RAW=$(bash "$HERE/anchor.sh" "$REPO" "$R_ISSUE" "${R_FIXED:--}" \
        --path "${RP[0]}" --limit 1 2>&1 || true)
    else
      ANCHOR_RAW=$(bash "$HERE/anchor.sh" "$REPO" "$R_ISSUE" "${R_FIXED:--}" \
        --limit 1 2>&1 || true)
    fi
    ANCHOR_BLOCK=$(printf '%s\n' "$ANCHOR_RAW" | awk '/^=== 范围概览/{exit} {print}')
  else
    ANCHOR_BLOCK="（未提供 --issue-ref，锚点卡未预填）"
  fi

  # --- VERIFY 行：只接受 VERIFY| 开头的原始行，去重后原样保留 --------------
  V_ACC=""
  add_verify_line() {
    case "$1" in VERIFY\|*) ;; *) return 0 ;; esac
    case "$V_ACC" in *"$1"*) return 0 ;; esac
    V_ACC="${V_ACC}${1}"$'\n'
  }
  if [ -n "$VERIFY_LINE_CLI" ]; then
    while IFS= read -r _l; do add_verify_line "$_l"; done <<< "$VERIFY_LINE_CLI"
  fi
  if [ -n "${DR_REPORT_VERIFY_LINES:-}" ]; then
    while IFS= read -r _l; do add_verify_line "$_l"; done <<< "$DR_REPORT_VERIFY_LINES"
  fi
  if [ -n "$R_VERIFY_FILE" ] && [ -f "$R_VERIFY_FILE" ]; then
    while IFS= read -r _l; do add_verify_line "$_l"; done \
      < <(grep -E '^VERIFY[|]' "$R_VERIFY_FILE" 2>/dev/null || true)
  fi
  if [ -n "$V_ACC" ]; then
    V_BLOCK=$(printf '%s' "$V_ACC")
  else
    V_BLOCK="（未提供 verify.sh 输出 —— 用 --verify-file / --verify-line 传入；不得臆造验证结果）"
  fi

  # --- 摘要/方案里预填的字段 ------------------------------------------------
  SUM_COMMIT="<待填>"
  SUM_VERSION="<待填>"
  SOL_PLAN="<待填：升级至 <修复版本> / 应用 commit>"
  if [ -n "$CAND_SHA" ]; then
    SUM_COMMIT="\`${CAND_SHORT}\`（${CAND_SUBJ}）"
    if [ "$ATTRIB_AMBIG" = "yes" ]; then
      SUM_VERSION="多条发布线（见版本归属明细）"
      SOL_PLAN="按用户实际使用的发布线升级至对应修复版本，或 backport commit \`${CAND_SHORT}\`"
    elif [ -n "$ATTRIB_TAG" ]; then
      SUM_VERSION="\`${ATTRIB_TAG}\`${ATTRIB_DATE:+（${ATTRIB_DATE}）}"
      SOL_PLAN="升级至 \`${ATTRIB_TAG}\`，或 backport commit \`${CAND_SHORT}\`"
    else
      SUM_VERSION="（未进入任何发布标签，仅定位到 commit \`${CAND_SHORT}\`）"
      SOL_PLAN="应用 commit \`${CAND_SHORT}\`（仓库无发布标签）"
    fi
  fi

  if [ "${#RP[@]}" -gt 0 ]; then
    PATHS_DISPLAY=$(for _p in "${RP[@]}"; do printf '  - %s\n' "$_p"; done)
  else
    PATHS_DISPLAY="  - （未提供，用 --path 传入）"
  fi
  ERR_DISPLAY="${R_ERRTEXT:-（未提供报错原文 —— 用 --error-file 传入）}"
  if [ -n "$CAND_SHA" ]; then
    CAND_BLOCK=$(printf '候选 commit  `%s`（%s）\n提交日期     %s\n改动规模：\n%s' \
      "$CAND_SHORT" "$CAND_SUBJ" "$CAND_DATE" "${CAND_STAT:-（无 diffstat）}")
  else
    CAND_BLOCK="（未提供可解析的 --candidate，修复对照未预填）${CAND_NOTE:+ ${CAND_NOTE}}"
  fi

  # --- 骨架输出 --------------------------------------------------------------
  printf '%s\n' '# <一句话问题简述>分析报告'
  printf '\n'
  printf '> 结论摘要：<一句话根因> / 修复 commit %s / 修复版本 %s / 可信度 <待填：高|中|低 —— 依据；叙述不得放大等级>\n' "$SUM_COMMIT" "$SUM_VERSION"
  printf '>\n'
  printf '> 预填字段来自取证脚本原始输出，**不得改写**；带 <…> 的占位符由叙述补全（对应 `references/analysis-report.md`）。\n'
  printf '\n'
  cat <<'EOF'
## 1. 问题现象描述
- 现场观察：<谁在什么环境看到什么（含触发条件）>
EOF
  printf -- '- 环境信息：仓库 `%s` / 问题版本 `%s`\n' "$REPO_NAME" "${R_ISSUE:-<未提供>}"
  printf -- '- 关键证据：\n'
  printf '  - 涉及路径：\n'
  printf '%s\n' "$PATHS_DISPLAY"
  printf '  - 行范围（基于问题版本）：%s\n' "${RANGE:-<未提供>}"
  printf '  - 报错原文：\n'
  printf '````text\n'
  printf '%s\n' "$ERR_DISPLAY"
  printf '````\n'
  printf -- '- 初步排查与已排除项：<待填>\n'
  printf '\n'
  cat <<'EOF'
## 2. 问题分析
### a. 现场日志分析
<待填：统计（命令 + 条数）/ 原文 / 指向哪个组件·进程·源码位置>

### b. 代码梳理
<待填：调用链 `A → B → C`、关键函数与参数语义、当前版本的实际行为>

### c. 验证
#### 本次取证执行的验证（VERIFY 行，脚本原始输出）
````text
EOF
  printf '%s\n' "$V_BLOCK"
  printf '````\n'
  printf '#### 版本归属\n'
  printf '````text\n'
  printf '%s\n' "$ATTRIB_BLOCK"
  printf '````\n'
  cat <<'EOF'
#### 现场调试证据
<无则写「无（未提供）」，不得补造；如有，注明「由现场提供」>

### d. 修复对照
````text
EOF
  printf '%s\n' "$CAND_BLOCK"
  printf '````\n'
  cat <<'EOF'
- 对照分析：<待填：`git show <fix>` 的 diff 关键行 → 它如何改变同一场景的处理逻辑>

## 3. 分析结果
<待填：每个子问题一句话根因（条件 → 行为 → 后果），不引入第 2 节之外的新信息>
- 可信度：<与结论摘要一致，不得放大>

## 4. 解决方案
### 问题 1：<名称>
EOF
  printf -- '- 方案：%s\n' "$SOL_PLAN"
  cat <<'EOF'

- 影响范围：<待填：执行后什么会变、什么不受影响、有什么风险>
- 具体操作：<待填：前置检查 → 业务窗口 → 安装/应用 → 生效命令 → 验证命令>
- 可信度与降级理由：<待填，与结论摘要一致；多候选/多发布线逐条列出，不强行择一>

## 5. 后续计划与建议
<待填：预防性建议 / 现场观察到的其它风险 / 未确定项与补验路径>

---
## 附录：取证资产（脚本原始输出）

### 锚点卡（anchor.sh）
````text
EOF
  printf '%s\n' "$ANCHOR_BLOCK"
  printf '````\n'
  printf '### 版本归属（version_attribution）\n'
  printf '````text\n'
  printf '%s\n' "$ATTRIB_BLOCK"
  printf '````\n'
  printf '### VERIFY 行（verify.sh）\n'
  printf '````text\n'
  printf '%s\n' "$V_BLOCK"
  printf '````\n'
  exit 0
fi

# --- 判定仓库是否开源 --------------------------------------------------------
# 只看 origin 的 URL。本地仓库没有 origin 时按"私有/本地"处理 ——
# 那正是"非开源代码"的典型形态（用户手上的一份本地 git 仓库）。
ORIGIN_URL=$(git -C "$REPO" remote get-url origin 2>/dev/null || true)
ISSUE_URL=""
case "$ORIGIN_URL" in
  *github.com*)
    ISSUE_URL=$(printf '%s' "$ORIGIN_URL" \
      | sed -E 's#^git@github\.com:#https://github.com/#; s#\.git$##')/issues/new ;;
  *gitlab.com*|*gitlab.*)
    ISSUE_URL=$(printf '%s' "$ORIGIN_URL" \
      | sed -E 's#^git@([^:]+):#https://\1/#; s#\.git$##')/-/issues/new ;;
  *gitee.com*)
    ISSUE_URL=$(printf '%s' "$ORIGIN_URL" \
      | sed -E 's#^git@gitee\.com:#https://gitee.com/#; s#\.git$##')/issues/new ;;
esac

IS_OPEN_SOURCE=0
[ -n "$ORIGIN_URL" ] && IS_OPEN_SOURCE=1

# 报错原文（截断，避免把几兆日志灌进报告）
ERRTEXT=""
if [ -n "$ERRFILE" ] && [ -f "$ERRFILE" ]; then
  ERRTEXT=$(head -n 60 "$ERRFILE" 2>/dev/null || true)
fi

# 判据文本里挑几个有代表性的符号出来做"可疑点"提示
SYMS_HINT=$(printf '%s\n' "$CRITERIA" | awk 'length($0)>=4 { print; n++; if (n>=6) exit }')

LATEST_SHORT=$(short_sha "$REPO" "$LATEST" 2>/dev/null || printf '%s' "$LATEST")
LATEST_SUBJ=$(subject_of "$REPO" "$LATEST" 2>/dev/null || true)

# 仓库名（报告标题用）
REPO_NAME=$(basename "$(git -C "$REPO" rev-parse --show-toplevel 2>/dev/null || printf '%s' "$REPO")")

# 本地仓库也可能有"看起来开源"的 remote，但 URL 是私有的。
# 判据只看"有没有 remote"，具体是公网还是内网由用户自己判断 ——
# 报告里会明确写出 remote URL，让用户核对。
if [ "$IS_OPEN_SOURCE" = "1" ] && [ -n "$ISSUE_URL" ]; then
  # ========================================================================
  # 开源项目：社区 issue 草稿
  # ========================================================================
  cat <<EOS

###############################################################################
# 下一步：向上游社区报告这个问题
#
# ⚠ 下面是一份**草稿**，需要你确认后自己粘贴出去 —— 本工具不会替你发 issue。
###############################################################################

【在哪里提】
  remote: $ORIGIN_URL
  提 issue 入口: $ISSUE_URL
  （如果上游用邮件列表 / Bugzilla / Jira，请到项目首页查「Contributing」或「Support」）

【提交前先搜一下】
  相同问题可能已经有人报过，先按报错里的关键符号搜一遍：
    $(printf '%s\n' "$SYMS_HINT" | awk 'NF { print; exit }' | tr -d '\n')
  避免重复提单。搜到了就补充你的复现信息，而不是另开一单。

------------------------- issue 草稿（从这里复制）-------------------------
标题：[Bug] $(printf '%s\n' "$SYMS_HINT" | awk 'NF { print; exit }' | tr -d '\n') 在 ${REPO_NAME} 最新代码上仍有问题

## 问题描述

在 \`${REPO_NAME}\` 上发现一处缺陷：**在最新代码（${LATEST_SHORT}）上仍然存在**。

涉及文件：
$(printf '%s\n' $PATHS | sed 's/^/  - /')
$( [ -n "$RANGE" ] && printf '  行范围（基于问题版本）: %s\n' "$RANGE" )

最早确认有问题的版本：\`${BAD_REF}\`
最新复核的代码：\`${LATEST_SHORT}\`（${LATEST_SUBJ}）

## 报错信息

\`\`\`
${ERRTEXT:-（请在这里粘贴完整的报错日志 / 堆栈 / 编译错误）}
\`\`\`

## 复现步骤

1. 检出最新代码：

   \`\`\`bash
   git checkout ${LATEST}
   \`\`\`

2. 复现命令：

   \`\`\`bash
$( [ -n "$RUNCMD" ] && printf '%s\n' "$RUNCMD" | sed 's/^/   /' || printf '   # 请补充：一条能在坏版本上失败、在好版本上成功的命令\n' )
   \`\`\`

   退出码约定：返回 0 表示问题仍然存在，返回 1 表示问题已消失。

## 期望行为

$(printf '%s\n' "$SYMS_HINT" | awk 'NF { print; n++; if (n>=3) exit }' | sed 's/^/  - 上述位置的 /; s/$/ 应当被修正（不再出现该缺陷特征）。/')

## 补充信息

- 缺陷特征（用于定位的文本/符号）：
$(printf '%s\n' "$SYMS_HINT" | sed 's/^/  - /')
- 我确认：在最新代码上按上面的步骤仍能复现。
- 如果这不是一个 bug，而是我用法不对，麻烦指出正确用法。

------------------------- 草稿结束 ---------------------------------------

【给社区的附注】
  若上游说"这个已经修过了"，请把该 commit / PR 链接发回来 ——
  我们可以用本工具的版本归属能力核对它是否真的包含了修复，
  以及修复落在哪个发布版本里。

###############################################################################
EOS
else
  # ========================================================================
  # 私有 / 本地项目：修改建议
  # ========================================================================
  cat <<EOS

###############################################################################
# 下一步：这个问题在最新代码上仍然存在，需要修改。
#
# 下面是一份**修改建议草稿**，交给开发人员评估 ——
# 它不是已经验证过的补丁，没有构建过、没有跑过测试。
# 请当作"定位线索 + 需要核对的清单"，而不是"可以直接合入的修复"。
###############################################################################

【结论】
  最新代码 ${LATEST_SHORT}（${LATEST_SUBJ}）上，缺陷特征仍然存在。
  判据：${CRITERIA:+$(
    printf '%s' "$CRITERIA" | awk 'NF { print; exit }'
  )}
$( [ -n "$ORIGIN_URL" ] && printf '  仓库 remote: %s（看起来不是公开的 GitHub/GitLab/Gitee 仓库，按私有项目处理）\n' "$ORIGIN_URL" )

【定位到的可疑代码】
$(printf '%s\n' $PATHS | sed 's/^/  - /')
$( [ -n "$RANGE" ] && printf '  行范围（基于问题版本 %s）: %s\n' "$BAD_REF" "$RANGE" )

【报错现场】
\`\`\`
${ERRTEXT:-（未提供报错原文文件 —— 请用 --error-file 传入，建议会更具体）}
\`\`\`

【建议的排查方向】
1. 先确认缺陷特征对应的是哪一段逻辑。
   用下面的命令把相关行和它们的归属提交列出来：

   \`\`\`bash
$(printf '%s\n' $PATHS | while read -r pp; do
  [ -n "$pp" ] || continue
  printf '   git -C "%s" log -p -L %s:%s HEAD\n' "$REPO" "${RANGE:-1,50}" "$pp"
done)
   \`\`\`

2. 对照报错信息与代码，确认**触发条件**到底是什么：
   - 是不是空指针 / 未初始化变量 / 越界？
   - 是不是某个宏、结构体成员、枚举值没有定义？
   - 是不是条件判断写反了、或者少了一层校验？
   - 是不是资源（句柄 / 锁 / 缓冲区）的生命周期有问题？

3. 修复方向（按报错类型选一个，**不要照抄**）：
   - 空指针 → 在使用前补判空，并明确"为空时"的语义（返回错误码 / 用默认值 / 提前返回）。
   - 越界 → 用带长度的接口替换无界接口（strcpy → strncpy / memcpy → 显式长度），
     并补上长度来源可信性的检查。
   - 缺少宏/声明 → 补上定义或 include，并确认它是否应该在公共头文件里。
   - 条件写反 → 修正判断，并确认所有分支的返回值语义一致。
   - 生命周期 → 明确所有权与释放点，必要时用 RAII / defer 收敛。

【必须补的回归测试】
  光改代码不够 —— 请补一个**能在修复前失败、修复后通过**的测试：
$( [ -n "$RUNCMD" ] && printf '  现有的判据命令可以直接改成测试用例：\n    %s\n' "$RUNCMD" )
  建议把它接进 CI，防止这个缺陷再次回来。

【交回给开发人员的核对清单】
  - [ ] 已复现问题（在 ${LATEST_SHORT} 上）
  - [ ] 已定位到具体的触发条件，而不仅仅是"这行看着可疑"
  - [ ] 修复后原判据命令返回 1（缺陷已消失）
  - [ ] 已补回归测试，且该测试在**修复前**确实会失败
  - [ ] 已确认没有破坏其它调用点（同文件 / 同模块的其它使用者）

###############################################################################

【之后怎么做】
  修改完成后，可以用本工具核对：
  1. 确认修复落在哪个版本：
     bash version_bisect.sh <repo> ${BAD_REF} <修复后的版本> --path <file> ...
  2. 确认是哪个 commit 修的、以及为什么：
     bash verify.sh <repo> <candidate> --A ${BAD_REF} --B <修复后的版本> ...
EOS
fi

# 机器可读的出口标记，方便调用方/上层 agent 判断下一步
printf '\nREPORT_KIND=%s\n' "$([ "$IS_OPEN_SOURCE" = "1" ] && [ -n "$ISSUE_URL" ] && printf 'upstream-issue' || printf 'fix-suggestion')"
printf 'REPORT_DRAFT_ONLY=yes\n'
[ -n "$ISSUE_URL" ] && printf 'ISSUE_URL=%s\n' "$ISSUE_URL"
printf 'LATEST_STATUS=BAD\n'
exit 0
