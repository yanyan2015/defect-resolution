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
# 用法（一般不由人直接调用，由 version_bisect.sh 在确认最新版仍 BAD 后调用）：
#   report.sh <repo>
#
# 通过环境变量传参（避免长命令行把报错原文挤爆）：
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

REPO="${1:-}"
[ -n "$REPO" ] || die "用法: report.sh <repo>"
require_git_repo "$REPO"
REPO=$(cd "$REPO" && pwd)

ERRFILE="${DR_REPORT_ERROR_FILE:-}"
PATHS="${DR_REPORT_PATHS:-}"
RANGE="${DR_REPORT_RANGE:-}"
BAD_REF="${DR_REPORT_BAD_REF:-}"
LATEST="${DR_REPORT_LATEST:-}"
RUNCMD="${DR_REPORT_RUN_CMD:-}"
CRITERIA="${DR_REPORT_CRITERIA:-}"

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
SYMS_HINT=$(printf '%s\n' "$CRITERIA" | awk 'length($0)>=4' | head -n 6)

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
    $(printf '%s' "$SYMS_HINT" | head -1 | tr -d '\n')
  避免重复提单。搜到了就补充你的复现信息，而不是另开一单。

------------------------- issue 草稿（从这里复制）-------------------------
标题：[Bug] $(printf '%s' "$SYMS_HINT" | head -1 | tr -d '\n') 在 ${REPO_NAME} 最新代码上仍有问题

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

$(printf '%s\n' "$SYMS_HINT" | head -3 | sed 's/^/  - 上述位置的 /; s/$/ 应当被修正（不再出现该缺陷特征）。/')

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
    printf '%s' "$CRITERIA" | head -1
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
