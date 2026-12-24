---
name: defect-resolution
description: "从 Git 历史取证，确认某个缺陷在哪个发布版本、哪次提交被修复，并解释该提交为何能消除缺陷；支持开源仓库与本地私有仓库。Find which release and which commit fixed a given error, and why that commit eliminates it. Use when the user supplies an error log / stack trace / compile error (optionally with the offending code path) and asks which version or commit fixed it — 触发词：缺陷归因、这个 bug 在哪个版本修好的、哪个版本修复了这个报错、定位修复的 commit、是哪个 commit 修好了、找到引入/修复 bug 的提交、这个报错是哪个提交解决的、输出分析报告、explain what fixed this error、find the fix commit、upstream fix attribution、root-cause commit hunting、本地代码/私有仓库的 bug 归因。Do NOT use for: 编写新修复、纯 blame 作者归属提问、常规 git 操作、代码评审、与具体报错无关的历史考古。"
---

# Defect Resolution

从 Git 历史确认一个具体缺陷首次被修复的发布版本与 commit，并用代码证据解释该提交为什么消除了缺陷。

适用：用户给出报错信息（最好附带出错代码路径，但不是必需），询问“哪个版本 / 哪个 commit 修好的”或“这个报错为什么消失了”。
不适用：编写新修复、纯 blame 作者提问、常规 Git 操作、代码评审。若修复 commit 已知且只需解释代码，按快速模式直接阅读 diff 即可。

## 输入契约

| 输入 | 必需 | 形态 | 缺失时 |
|---|---|---|---|
| 报错信息 | 是 | 日志 / 堆栈 / 编译错误 | — |
| 出错代码路径 | 建议（非必需） | `文件[:函数][:行范围]` | 从日志/堆栈抽符号与路径线索，再用符号搜索、全仓 pickaxe、blame 与跨路径扩散定位；仍无法定位时说明证据不足并降级输出（仍可给出 commit/版本线索或 UNKNOWN） |
| 仓库 | 是 | 本地目录或 URL（需用户授权才会 clone） | — |
| 问题版本 | 建议 | tag / branch / commit | 取修复 commit 的父提交 |
| 修复版本 | 建议 | tag / branch / commit | 省略或写 `-`：按仓库最新代码逐版本判定 |
| 已修复代码 | 选填 | 版本引用或文本片段 | 用符号与报错文本反查 |
| 复现命令 | 选填 | 满足下方三态约定的命令 | 只做静态验证，可信度上限为中 |

仓库没有 tag 时，用 commit 与分支作为锚点并明确说明无法给出发布版本号。非 Git 目录没有历史可取证，应直接说明边界，不要用 `git init` 伪造历史。

## 执行模式

先按任务复杂度选模式，三种模式共用同一套脚本与算法：

| 模式 | 适用 | 执行内容 |
|---|---|---|
| 快速 | 修复 commit 已知，只需解释 diff；历史很短 | 直接 `git show` 与代码阅读，可选 `verify.sh --no-run` 做静态对照；不必跑完整取证 |
| 标准 | 用户给出问题版本与修复版本，或只给问题版本 | 版本判定 → `collect.sh` → `inspect.sh` → `verify.sh`（静态，或在授权后运行复现命令） |
| 深度取证 | 多候选、多发布线、merge / backport、跨文件或行漂移，或需要正式分析报告 | 全部取证通道 + 多路径/多判据判定 + 真实 bisect 或反向验证 + `report.sh --report` |

`--run-cmd` 会执行仓库中的构建或测试逻辑并继承当前环境，只有在用户确认并提供命令后才运行。任何可能改动工作树的操作只允许在临时 worktree 中执行。

## 脚本

脚本位于本 skill 的 `scripts/`，用绝对路径调用。

| 脚本 | 阶段 | 用途 | 常用选项 |
|---|---|---|---|
| `acquire.sh` | 0 | 本地仓库检查 / 远程 blobless clone | `--dest` `--checkout` `--full` `--offline` |
| `anchor.sh` | 1 | 锚点卡、候选计数、版本序列 | `--path` `--limit`；修复版本可用 `-` 降级 |
| `version_bisect.sh` | 1.5 | 逐发布版本判定首次修复版本 | `--path` `--range-path` `--contains` `--contains-path` `--sym` `--sym-path` `--missing` `--missing-path` `--run-cmd` `--timeout` `--all-versions` `--tag-list` `--error-file` |
| `extract_symbols.py` | 2 | 从报错文本抽取符号与关键词（Python 可选） | `--kind syms\|greps\|paths` |
| `collect.sh` | 2 | 六通道候选发现与证据表 | `--path` `--range` `--sym` `--symfile` `--grepfile` `--fixed` `--wide` `--no-G` `--min-weight` |
| `inspect.sh` | 3 | 单候选语义卡片与版本归属 | `--path` `--sym` `--symfile` `--range` `--fixed` `--error-file` |
| `verify.sh` | 4 | 父提交对比、反向验证、真实 bisect | `--A` `--B` `--path` `--sym` `--range` `--fixed` `--run-cmd` `--timeout` `--mainline` `--keep` `--no-run` |
| `report.sh` | 6 | 最新版仍未修复时的 issue 草稿 / 修改建议；`--report` 输出报告骨架 | `--report` `--issue-ref` `--fixed-ref` `--candidate` `--path` `--range` `--error-file` `--verify-file` |

## 工作流

### 阶段 0：仓库就绪

本地仓库直接使用。远程仓库先获得用户授权，再 `acquire.sh <url> [ref]`；默认 blobless clone 保留完整提交历史，禁止浅克隆。私有或敏感仓库使用 `--offline`

检查 `git rev-parse --is-shallow-repository`；浅克隆会让 blame、pickaxe、merge-base 失真，应 `git fetch --unshallow` 或降低可信度。记录 `REPO=` 与 `HEAD=`，后续命令显式 `git -C <repo>`。

### 阶段 1：锚点与版本序列

运行 `anchor.sh <repo> <问题版本> <修复版本|-> [--path P]`，解析两个锚点到 commit，计算 merge-base 与候选数量，并输出版本序列（`TAG_SEQUENCE=`；存在多条发布线时为 `LINE_i_TAG_SEQUENCE=`）。

版本序列由 `lib.sh` 统一生成：annotated tag 先解引用到 commit；发布线由 first-parent 拓扑确定，主干与维护分支即使 merge 也不合并成一条线；线内先后由提交拓扑决定，不使用 creatordate；同一 commit 上有多个 tag 时全部保留并按 tag 名确定性排序。不同发布线的版本不能互相比较。

候选超过 2000 个或大部分提交与该路径无关时，先收窄：限定路径、`--no-merges` 对比（merge 可能带入修复）、按 message 关键词过滤。

若用户未给出错路径：先从报错日志/堆栈提取文件名、函数名、宏、符号与错误文本，再执行符号搜索、`collect.sh --wide` 全仓 pickaxe、跨路径扩散和 blame；不要因为缺少路径直接拒绝取证。无法定位到可信路径时，明确说明证据不足，只给出可验证的线索或 UNKNOWN。

### 阶段 1.5：版本维度判定

```bash
$S/version_bisect.sh <repo> <坏版本> [<好版本>|-] \
  --path <file> [--path <file2> ...] [--range S,E] \
  --contains '<报错现场文本>' | --sym '<符号>' | --missing '<修复后出现的内容>' \
  [--contains-path <file>=<文本>] [--sym-path <file>=<符号>] [--missing-path <file>=<内容>] \
  --run-cmd '<命令>'
```

判据语义：

- 全局 `--contains` / `--sym`：坏版本中任一候选路径存在该内容才有效；后续任一候选路径仍含它即 BAD，全部不含且路径可读才满足。
- 全局 `--missing`：坏版本中所有候选路径都不含它才有效；后续任一候选路径出现它即满足（不是要求每个路径都出现），全部路径均不含且可读才 BAD。
- 路径绑定 `--contains-path PATH=TEXT` / `--sym-path PATH=SYM` / `--missing-path PATH=TEXT`：只检查指定路径；多路径不同文件使用不同判据时使用绑定形式。`--range-path PATH=S,E` 为自动比较指定路径单独行范围。
- 多个判据之间为 AND；任一路径/判据明确不满足即 BAD，否则有路径不可读或无法确认即 UNKNOWN，全部满足才 GOOD。文件被删除、重命名或无法读取时为 UNKNOWN，不视为修复。
- `--run-cmd` 与静态判据互斥。

自动判据（只给 `--path`，未给任何显式判据）：每个路径独立提取坏版本基线并比较是否 `UNCHANGED` / `CHANGED`。代码变化不能证明缺陷消失，因此自动判据只用于候选筛查与变化检测，逐版本状态保持 `UNKNOWN`，输出 `AUTO_CRITERION=HEURISTIC_ONLY`、`AUTO_TABLE=...`、`AUTO_EARLIEST_CHANGED=...`，`ATTRIBUTION_STATUS=HEURISTIC_ONLY`，**不输出 `FIX_VERSION`**。要确认修复版本，必须提供 `--contains` / `--sym` / `--missing`（可绑定路径）或 `--run-cmd`。

`--run-cmd` 退出码约定（`verify.sh` 相同）：

| 退出码 | 状态 | 含义 |
|---|---|---|
| 0 | VERIFIED_BAD | 缺陷仍然存在 |
| 1 | VERIFIED_GOOD | 缺陷已经消失 |
| 125 或其它 | UNKNOWN | 无法判断；非预期退出码不能当作 GOOD |

超时由 `--timeout`（默认 300 秒，或环境变量 `DR_CRITERION_TIMEOUT`）控制；超时会终止整个进程组，并将该版本记为 UNKNOWN。

逐版本判定输出：

```text
TAG_SEQUENCE=v1.0.0 v1.1.0 v1.2.0
VERSION_TABLE=
v1.0.0=VERIFIED_BAD,v1.1.0=UNKNOWN,v1.2.0=VERIFIED_GOOD,
ATTRIBUTION_STATUS=UNKNOWN_GAP
FIX_VERSION=
FIX_VERSION_RANGE=v1.0.0..v1.2.0
EARLIEST_VERIFIED_GOOD=v1.2.0
LAST_VERIFIED_BAD=v1.0.0
UNKNOWN_GAP=v1.1.0
```

`FIX_VERSION` 仅在以下条件都成立时非空：首个 VERIFIED_GOOD 之前的版本全部为 VERIFIED_BAD，且 GOOD 之后没有 VERIFIED_BAD。其余状态：

| ATTRIBUTION_STATUS | 含义 |
|---|---|
| `VERIFIED` | 首次修复版本已确认，`FIX_VERSION` 非空 |
| `UNKNOWN_GAP` | 坏版本与最早 GOOD 之间存在 UNKNOWN，只能给出可能区间 |
| `NO_VERIFIED_BAD` | 首个 GOOD 之前没有已验证坏版本（如 UNKNOWN→GOOD、GOOD→GOOD） |
| `NO_VERIFIED_GOOD` | 序列中没有 VERIFIED_GOOD |
| `REGRESSION` | GOOD 之后又出现 VERIFIED_BAD，状态不单调 |
| `MULTIPLE_RELEASE_LINES` | 多条发布线均有结果，逐线查看 `LINE_i_*` 字段 |
| `HEURISTIC_ONLY` | 只有自动代码比较（UNCHANGED/CHANGED），没有可证明缺陷状态的判据；`FIX_VERSION` 为空 |

修复版本省略或为 `-` 时，脚本按 HEAD 判定最新代码，输出 `LATEST_STATUS=BAD|GOOD|UNKNOWN` 与 `LATEST_COMMIT`。最新代码仍为 BAD 时会调用 `report.sh` 生成下一步草稿；先向用户说明结论。

### 阶段 2：候选发现

先用 `extract_symbols.py` 从报错中抽取符号与关键词（Python 不可用时人工挑选 2–3 个高特异符号），再运行：

```bash
$S/collect.sh <repo> <A> <B> --path <file> [--range S,E] --symfile <syms> \
  --grepfile <greps> --error-file <err> [--fixed <fixed-code>] --min-weight 2
```

六条通道：`-L` 行范围历史；两版 blame（内容锚定，覆盖行漂移）；pickaxe `-S` / `-G`；已修复代码逐行反查；commit message / issue 关键词；跨路径扩散（同目录、构建与依赖文件、符号全仓改动）。权重用于排序候选，不代表结论可信度；同一提交在多条相关通道命中不构成独立证据数量，message 命中 issue 编号也不足以判定强候选。`CAND|` 行为机器可读输出。

### 阶段 3：候选筛选与确认

用 `inspect.sh` 检查候选：自动排除纯空白、纯注释、仅文档/测试/版本号、重命名搬运；报告符号在父提交与候选提交中的变化、修复代码行落点、版本归属与 diff。

- 强候选：代码变化直接改变缺陷触发条件（符号、条件判断、边界、初始化、类型、资源生命周期或构建配置），并与报错语义对应。
- 中等候选：存在相关性，如只命中 message / issue、只改邻近文件或改动规模相近，因果尚未建立。
- 弱候选：仅有间接关联证据。
- 排除：格式、注释、搬家、仅文档/测试/版本号，或明确与触发条件无关。

在标准与深度模式中，将候选按档位呈现给用户并等待确认后再进入验证。快速模式可直接给出机制解释。

### 阶段 4：确定性验证

`verify.sh <repo> <candidate> --A <A> --B <B> [--path P] [--sym S]... [--range S,E] [--fixed F] [--run-cmd CMD]`

验证方法互补：B 对比父提交与候选提交的报错符号与报错区内容；D 计算版本归属；C 在修复版本 worktree 上 revert 候选，检查触发条件是否重建；A 有复现命令时在临时 worktree 中执行真实 `git bisect run`，否则做静态区间扫描。至少使用两种方法交叉验证；代码发生变化不等于缺陷被修复。

报告未通过、inconclusive 与未执行的原因。`--keep` 保留临时 worktree 供人工排查；其余情况在正常退出、异常退出和信号中断时清理。

### 阶段 5：解决机制

按四段式解释：触发条件（修复前的具体代码行与条件）→ 候选提交的变更 → 消除机制（变更如何破坏触发条件）→ 反事实自检（只回退关键行，缺陷是否必然重现）。无法完成反事实验证时降低可信度。

### 阶段 6：输出

默认输出简短结论：

```markdown
## 结论
- 修复 commit：`<hash>`（`<subject>`）
- 修复版本：`<tag>`（首次包含修复的发布版本，`<date>`）或“多条发布线，分别列出”
- 缺陷版本：`<tag>`（同发布线上最后一个仍含缺陷的版本）
- 可信度：高 / 中 / 低 —— `<依据>`

## 证据链
1. 版本锚点与版本序列：`<A>`、`<B>`、`TAG_SEQUENCE` / `LINE_i_TAG_SEQUENCE`
2. 定位依据：blame / pickaxe / -L / message 的实际命中
3. 语义筛选：关键 diff 行与触发条件的关系
4. 交叉验证：方法 A / B / C / D 各自结果（含 UNKNOWN、未执行原因）
5. 版本归属：`ATTRIBUTION_STATUS` 与 `FIX_VERSION`、`EARLIEST_VERIFIED_GOOD`、`LAST_VERIFIED_BAD`、`UNKNOWN_GAP`

## 解决机制
- 触发条件 / 变更内容 / 消除机制 / 反事实自检

## 未确定项（如有）
- 候选、无法验证项与进一步区分建议
```

需要面向他人交付的完整分析报告时，按 `references/analysis-report.md` 执行，并用 `report.sh --report` 生成骨架：锚点卡、版本归属与 `VERIFY|` 行由脚本预填，模型只补叙述，不得改写或放大预填字段。`report.sh` 在最新版仍未修复时只生成 issue 草稿或修改建议草稿，不联网、不发送、不读凭据。

## 可信度

| 等级 | 条件 |
|---|---|
| 高 | 强候选唯一；方法 B 通过；能确定单一发布线上的首次修复版本；且真实 bisect、反向验证或明确的 issue 对应三者至少有一项 |
| 中 | 强候选唯一但只有静态证据；或仓库无 tag 只能给出 commit；或多候选里一个明显更强但未唯一确定 |
| 低 | 只有单通道弱证据；候选无法区分；发布线歧义无法解决；或历史不完整 |

降级理由必须写进结论；UNKNOWN、回归、多发布线不得描述为已确认的唯一修复版本。结论中的 hash、行号、issue 号必须来自实际命令输出。

## 按需加载的参考资料

| 场景 | 读取 |
|---|---|
| 仓库获取、URL/离线策略、完整性检查 | `references/repository-acquisition.md` |
| 复杂历史：行漂移、重命名、merge、pickaxe、blame | `references/git-forensics.md` |
| 候选分档、确认闸门、反向归因、backport | `references/candidate-triage.md` |
| 发布线、版本归属、多分支与无 tag 项目 | `references/version-attribution.md` |
| 判据设计、bisect、revert、可信度矩阵 | `references/verification.md` |
| 完整分析报告结构与脱敏约定 | `references/analysis-report.md` |
