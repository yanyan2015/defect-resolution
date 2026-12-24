# Design: Defect Resolution

本文记录主要设计取舍、被否决的方案以及相应约束，便于维护者判断改动的影响范围。

## 1. 目标与非目标

目标：为一条具体报错定位首次修复的发布版本与 commit，并给出可复核的证据链与消除机制。

非目标：编写修复、代码评审、替代 `git blame` 回答作者问题、联网查询 issue 内容。issue 编号只用于本地 commit message 匹配。

## 2. 候选发现与归因分离

候选发现追求召回，归因追求精确：

1. `collect.sh` 运行六条互补通道，按加权证据表排出候选。
2. `inspect.sh` 展示单个候选的 diff、符号变化与排除理由。
3. 用户确认后，`verify.sh` 用多种方法交叉验证。

权重与可信度是两个概念：权重决定候选排序，可信度由验证结果决定。修复代码行 pickaxe 权重最高，只说明该提交引入了给定代码；没有反事实验证时结论至多是中。同一提交在 `-S` 与 `-G`、`-L` 与 blame 等强相关通道重复命中属于相似证据；commit message 命中 issue 编号只是佐证，不能单独构成强候选。

### 六条通道

| 通道 | 召回来源 | 主要盲区 |
|---|---|---|
| `-L` 行范围历史 | 报错行区的完整演变 | 需要行号；跨重命名失效 |
| 两版 blame | 报错行与符号行的归属 | 只反映最后一次触碰；行号漂移 |
| pickaxe `-S` / `-G` | 符号增删与内容改写 | 常见符号噪音大 |
| 已修复代码反查 | 修复版特征行 | 需要用户提供文本 |
| commit message | issue、回滚、回归关键词 | 很多项目不写规范 message |
| 跨路径扩散 | 同目录、构建/依赖文件、全仓符号 | 权重低，需要人工确认 |

blame 采用内容锚定：把问题版本报错区的行内容定位到修复版本，再判断锚定区间内各行的归属。直接把问题版本行号套到修复版本会因插入或删除行而错位。

## 3. 版本轴与提交轴

用户问的是发布版本，Git 历史提供的是提交粒度。`version_bisect.sh` 先在离散的发布版本序列上判定缺陷状态，再把 `collect.sh` 的区间收窄到相邻的坏版本与好版本。

### 判据三态

最初的判据只区分 0 与“非 0”，把任意非 0 退出码当成已修复。构建命令因缺编译器、缺依赖失败时会得到虚假的修复版本。现在采用三态：

- `0` → `VERIFIED_BAD`
- `1` → `VERIFIED_GOOD`
- `125` 或其它 → `UNKNOWN`

超时同样归入 UNKNOWN。判据带 `--timeout`，超时终止整个进程组，防止子进程树残留。

### 归因状态与单调性

版本状态可能不单调，也可能被 UNKNOWN 打断。仅当首个 `VERIFIED_GOOD` 之前全部是 `VERIFIED_BAD`，且 GOOD 之后没有 `VERIFIED_BAD` 时，才输出 `FIX_VERSION` 与 `ATTRIBUTION_STATUS=VERIFIED`。其他情况分别输出：

- `UNKNOWN_GAP`：坏版本与最早 GOOD 之间有 UNKNOWN，给出 `FIX_VERSION_RANGE`；
- `NO_VERIFIED_BAD`：首个 GOOD 之前没有已验证坏版本；
- `NO_VERIFIED_GOOD`：没有已验证修复；
- `REGRESSION`：GOOD 之后重新出现 VERIFIED_BAD；
- `MULTIPLE_RELEASE_LINES`：多条发布线各自处理，顶层不合并为单一版本。

`EARLIEST_VERIFIED_GOOD`、`LAST_VERIFIED_BAD`、`UNKNOWN_GAP` 始终给出，便于复核。这样 `BAD → UNKNOWN → GOOD` 不会再被报告成确定的首次修复版本。

## 4. 发布线与版本归属

`git describe --tags --abbrev=0` 返回最近的上游 tag。修复位于两个 tag 之间时，它返回那个仍带缺陷的版本，因此不能作为修复版本。

早期版本归属按 creatordate 排序并用全局 `tag --no-contains` 找上一个版本。这有两个错误来源：

1. creatordate 是打标签时间，backport 往往晚打，与拓扑顺序相反；
2. `--no-contains` 混入其它分支的 tag，给维护分支用户建议一个主干版本。

另一个早期实现用普通祖先关系 `merge-base --is-ancestor` 判断同发布线。维护分支被合入主干后，普通祖先关系会把两条线连起来。

当前算法：

1. `list_release_tags` 一次读取 `refs/tags`，annotated tag 解引用到 commit；指向 blob/tree 的 tag 忽略。
2. 以 first-parent 意义上的最大 tag commit 为发布线末端，沿 `git rev-list --first-parent` 得到该线的 tag 序列（新→旧）。
3. 同一发布线内按拓扑顺序找最早包含修复的 tag。同一 commit 上有多个 tag 时全部保留，按名称排序取规范名称。
4. 多条发布线分别计算首次包含版本；结果不同时标记歧义并逐线输出，不跨线比较版本号。

`anchor.sh`、`version_bisect.sh`、`inspect.sh`、`verify.sh`、`report.sh` 共用 `lib.sh` 中的这套函数。版本归属回答“commit → 版本”，版本维度判定回答“版本 → 状态”，两者互相印证。

## 5. 验证方法

- **A 真实 bisect**：在临时 worktree 中 `git bisect start <B> <A>`，让“缺陷已消失”的一端成为 git 的 bad 端，判据脚本把 UNKNOWN 翻译为跳过。所有提交被跳过时输出 `inconclusive`。
- **B 父提交对比**：比较父提交与候选提交的符号与报错区内容。
- **C 反向验证**：在修复版本 worktree 上 revert 候选，检查触发条件是否重建。
- **D 版本归属**：确定首次包含修复的发布版本与上一个缺陷版本。

判据脚本通过独立文件传入 `git bisect run`，避免多层 shell 引号解析在 macOS 与 Linux 间出现差异。判据执行复用 `lib.sh` 的同一实现，退出码经文件传递，不依赖平台是否有 coreutils `timeout`。

## 6. 工作树、临时文件与信号

所有写操作在临时 `git worktree` 中执行。`verify.sh` 用统一的 EXIT/INT/TERM trap 管理 worktree；`--keep` 在清理前判断，保留时输出路径与清理命令。`version_bisect.sh` 复用同一超时执行函数并在 trap 中移除活动的 worktree、临时目录与判据进程组。

`git worktree` 不是安全沙箱。`--run-cmd` 继承用户环境与网络能力，安全边界与用户直接执行命令相同。

`acquire.sh --offline` 关闭 Git 网络协议与代理并跳过 fetch；它不提供操作系统级隔离。

## 7. Skill 结构与渐进式加载

`SKILL.md` 只保留定位、输入契约、三种执行模式、工作流、决策条件、输出格式与可信度规则。详细命令语义、判据设计、版本算法、报告结构与安全边界放在 `references/`，按任务场景读取：

- 仓库获取与离线策略 → `repository-acquisition.md`
- 行漂移、rename、merge、pickaxe → `git-forensics.md`
- 候选分档、确认闸门、反向归因、backport → `candidate-triage.md`
- 发布线与版本归属 → `version-attribution.md`
- bisect、revert、可信度矩阵 → `verification.md`
- 完整分析报告 → `analysis-report.md`

执行深度分为快速、标准、深度取证三种模式，共用脚本与算法。只有深度模式或用户要求时才生成完整分析报告。需要运行仓库构建或测试时遵守用户授权，不把未执行的操作写成已执行。

## 8. 跨平台

支持 Linux、macOS（系统 bash 3.2）与 Windows Git Bash。约束：

- 不使用 bash 4 特性（关联数组、`local -n` 等）。
- 不使用 BSD sed 与 GNU sed 语义不同的 `sed -i`，改写文件用 awk。
- 变量引用后紧跟多字节字符时写成 `${VAR}`，避免 bash 3.2 在 `set -u` 下误判变量名。
- 不使用可能缺失的 coreutils `timeout`，超时通过 bash 进程组实现。
- Git 输出解析使用 NUL 或 Tab 分隔，避免路径含空格、Tab 时切分错误。

## 9. 安装器

npm CLI 与 PowerShell 安装器都只做文件复制与带标记的指令段追加。卸载要求有效的 `.install-info.json` 且 `targetDir` 匹配；PowerShell 安装器还拒绝磁盘根、用户主目录、系统目录与源码目录，并解析符号链接与 Junction。`install.ps1` 以 UTF-8 BOM 保存，供 Windows PowerShell 5.1 正确读取中文。

## 10. 被否决的方案

- **用 `git describe` 当修复版本**：返回上一个仍含缺陷的 tag。
- **按 creatordate 排版本**：backport 晚打 tag，顺序失真。
- **用普通祖先关系分组发布线**：merge 会把维护分支并入主干。
- **在 `BAD → UNKNOWN → GOOD` 中跳过 UNKNOWN 输出 GOOD 版本**：无法证明 UNKNOWN 版本仍有缺陷。
- **只取首个 GOOD 就停止**：无法发现回归，也无法覆盖后续发布线。
- **用 coreutils `timeout`**：macOS 默认没有，Windows Git Bash 不保证存在。
- **`git bisect run bash -c "<cmd>"`**：跨平台 shell 引号解析不一致，改用脚本文件。
- **把全部规则塞进 `SKILL.md`**：每次触发都加载全部细节，重复且难以维护。

## 第二轮：判据扩展性与时间/merge 语义

- **自动判据不是缺陷判据**：只给 `--path` 时，每个路径独立提取坏版本基线，仅报告 `UNCHANGED` / `CHANGED`；逐版本状态保持 `UNKNOWN`，归因状态为 `HEURISTIC_ONLY`，不输出 `FIX_VERSION`。显式静态判据或 `--run-cmd` 才能给出 `VERIFIED_*`。
- **路径绑定判据**：`--contains-path PATH=TEXT`、`--sym-path PATH=SYM`、`--missing-path PATH=TEXT` 把判据绑定到指定路径，避免一个文件的判据误用到另一个文件；全局 `--missing` 的满足条件改为“任一候选路径含它”，不再要求所有路径同时出现。`--range-path` 支持每个路径独立自动比较范围。
- **聚合规则**：任一路径/判据明确不满足为 BAD；否则任一检查路径不可读或无法确认（包括重命名、删除）为 UNKNOWN；全部满足才 GOOD。
- **merge 反向验证**：merge commit 默认 `revert -m 1`（first-parent，与方法 B 的 `git show -m --first-parent` 一致），可用 `--mainline N` 覆盖；mainline 越界无法确定时输出 `inconclusive`，revert 冲突同样为 `inconclusive`。
- **跨平台超时**：使用 Bash 内建 `SECONDS` 计算实际经过时间，不按固定 tick 数。小数 `sleep` 不可用时每秒轮询，但截止时间仍接近 `--timeout` 设定值；进程组终止失败时降级到组长并告警。
- **版本基准**：以仓库实际 `package.json` 版本（当前 0.1.5）为唯一基准；所有展示版本号的文件与测试都与之对齐。
