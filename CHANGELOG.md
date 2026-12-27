# Changelog

本项目遵循 [Semantic Versioning](https://semver.org/lang/zh-CN/)。

## [Unreleased]

### Added

- **统一版本序列与发布线算法**（`lib.sh`）：annotated tag 先解引用到 commit，指向 blob/tree 的 tag 忽略；发布线由 first-parent 拓扑链确定（主干与维护分支即使 merge 也保持独立）；线内先后只由提交拓扑决定，不使用 creatordate；同一 commit 有多个 tag 时全部保留并按名称确定性排序。`anchor.sh`、`version_bisect.sh`、`inspect.sh`、`verify.sh`、`report.sh` 复用同一组函数
- **版本归因状态与字段**（`version_bisect.sh`）：逐版本状态为 `VERIFIED_BAD` / `VERIFIED_GOOD` / `UNKNOWN`；只有首个 `VERIFIED_GOOD` 前全部为 `VERIFIED_BAD` 且之后没有 `VERIFIED_BAD` 时才输出 `FIX_VERSION`。新增 `ATTRIBUTION_STATUS`（`VERIFIED` / `UNKNOWN_GAP` / `NO_VERIFIED_BAD` / `NO_VERIFIED_GOOD` / `REGRESSION` / `MULTIPLE_RELEASE_LINES`）、`FIX_VERSION_RANGE`、`EARLIEST_VERIFIED_GOOD`、`LAST_VERIFIED_BAD`、`UNKNOWN_GAP`、`REGRESSION` / `REGRESSION_VERSIONS`
- **多发布线分别判定**：`version_bisect.sh --all-versions` 或按好版本所属发布线分别输出 `LINE_<i>_*` 字段；顶层不合并不同发布线的结果。`inspect.sh` / `verify.sh` / `collect.sh` / `report.sh` 在多发布线结果不一致时标记歧义，不再回填单一修复版本
- **执行模式与渐进式加载**：`SKILL.md` 精简为定位、输入契约、快速 / 标准 / 深度取证三种模式、工作流与输出格式，详细命令语义按需读取 `references/` 下六篇文档
- **完整分析报告输出模式**（`references/analysis-report.md`）：除默认的简短结论外，可输出面向未参与取证者阅读的深度报告——问题现象（含环境与量化证据）→ 分层问题分析（现场日志统计与原文、代码梳理、验证、修复对照）→ 分析结果 → 分问题解决方案（影响范围/操作/验证）→ 后续计划与建议。结构提炼自两篇分析报告样例（已脱敏，仅保留结构与写法）；报告只是阶段 6 的呈现层扩展，内容全部来自取证结果，明确区分「本次取证执行的验证」与「用户提供的现场调试证据」，可信度与未确定项照常标注
- **报告骨架脚手架**（`report.sh --report`）：生成五段式报告骨架，并把锚点卡（`anchor.sh`）、版本归属（`version_attribution`）、候选 diffstat、`VERIFY|` 行（从 `--verify-file` / `--verify-line` 抽取）原样预填进正文与附录；模型只补 `<…>` 叙述，预填字段不得改写。缺输入时如实写「未预填 / 未提供」，`可信度` 始终留作占位符。配套硬性规则第 8 条「呈现层不得篡改结论」、确认闸门新增「顺便输出完整分析报告」选项
- **判据命令超时保护**（`--timeout SEC`，默认 300 秒，也可用环境变量 `DR_CRITERION_TIMEOUT`）：`--run-cmd` 执行的是**用户提供的命令**，它可能永远不返回（等网络、等 stdin、跑不完的测试、起了守护进程）。之前没有截止时间，bisect 会一直挂在那个提交上，整个取证流程看起来"卡死"。现在超时会杀掉**整棵进程树**（`set -m` 建独立进程组 + `kill -- -PGID`），只杀顶层进程会留下孤儿继续跑（`make → cc → ld` 这种嵌套很常见）。**超时归入 UNKNOWN，绝不当成 GOOD** —— "我没能在合理时间内得到结论" ≠ "缺陷已消失"，把它当成 GOOD 会输出一个基于超时假象的修复结论，比没有结论糟糕得多。没有用 coreutils 的 `timeout` 命令：macOS **没有**它（要 brew 装 coreutils 才有 `gtimeout`），依赖它就等于"部分平台能防卡死、部分平台不能"
- **多 harness 支持**（`bin/harnesses.js` + `bin/cli.js`）：一个安装器覆盖 Claude Code、Codex CLI、Gemini CLI、Qwen Code、Kimi Code、DeepSeek Harness、opencode、Hermes Agent、GitHub Copilot。`--target=auto|all|<id,...>` 与 `list` 子命令。本工具是 skill（markdown + 脚本）而非 MCP server，所以落点是 **skill 目录 + 各 harness 的指令文件**，不写进程配置。指令段用 `<!-- defect-resolution:begin/end -->` 包裹：**重复安装不重复追加**、**卸载只移除这一段**、用户写在同一文件里的其它内容原样保留
- **修复版本可选**：`version_bisect.sh` 的好版本可省略或写成 `-`，表示"不清楚问题是否已修复"，按仓库最新代码处理。脚本会**额外**对最新代码单独判一次（最新代码上可能没有 tag，只看版本序列推不出最新版状态），输出 `LATEST_STATUS=BAD|GOOD|UNKNOWN` 与 `LATEST_COMMIT`
- **最新版仍未修复时生成下一步**（`scripts/report.sh`）：开源项目 → 可直接粘贴的**社区 issue 草稿**（问题描述、影响版本、复现步骤、期望行为 + 提 issue 入口 + 提醒先搜重）；私有项目 → **修改建议草稿**（可疑代码位置、核对点、修复方向、必须补的回归测试、开发人员核对清单）。**只生成草稿，不发送任何东西**：没有网络调用、不读凭据、不打开浏览器。修复建议明确标注"不是已经验证过的补丁"
- **npm 安装方式**（`npx @yanyan2015/defect-resolution install`）：scoped 包自带 bin 安装器，把 skill 复制进 `~/.claude/skills/defect-resolution` 并检查 git/bash 可用性（只提示，不联网、不改 PATH）。跨平台，与 PowerShell 安装器、git clone 方式并存
- **版本维度判定**（`version_bisect.sh`，阶段 1.5）：在版本序列上逐个检查，确定 bug 在**哪个发布版本**消失。产出 `FIX_VERSION` / `STILL_BROKEN_BEFORE`，并把提交级取证区间收窄到个位数。四种判据：`--contains`（文本消失）/ `--sym`（符号消失）/ `--missing`（内容出现）/ `--run-cmd`（与 bisect 同约定）
- **版本归属**（方法 D）：给定 commit，算出首次包含它的发布版本 + 上一个仍含缺陷的版本。`inspect.sh` 与 `verify.sh` 均输出，「修复版本」也是 `collect.sh` 候选表的一列
- **版本序列输出**（`anchor.sh` 的 `TAG_SEQUENCE`）：提示修复可能落在区间内任一版本，而不只是用户给的"修复版本"那个
- **私有/本地项目支持**：`acquire.sh --offline` 关闭 Git 网络协议与代理并跳过 fetch（禁用认证提示、强制完整 clone；非操作系统级隔离）；非 git 目录给出明确诊断与三条出路，而非笼统报错
- **维护分支感知**：候选表附「所在分支」列；`references/candidate-triage.md` 新增 backport 场景的处理方式（同 bug 在主干与维护分支各修一次时给出两个候选）
- **`references/version-attribution.md`**：版本归属专篇 —— 三个概念的区分、开源项目的维护分支 / 无 tag / 快照发行版等真实复杂性
- **取证管线**：六条互补通道（`-L` 行范围历史、两版 blame 内容锚定、pickaxe `-S`/`-G`、已修复代码反查、commit message、跨路径扩散）+ 加权证据表
- **验证方法**：真实 `git bisect run`、父提交对比、反向验证（临时 worktree 内 revert），三者可交叉
- **语义筛选卡片**（`inspect.sh`）：自动排除纯空白/纯注释/仅文档测试/重命名搬家的提交
- **确认闸门**：阶段 3 后暂停，把强/弱/排除三档呈现给用户确认
- **降级链**：修复版本未知 / 问题版本未知 / 无复现命令 / 历史不完整 / 仓库无 tag，各有明确降级路径并标注可信度
- **反向归因**：同一套证据链可定位「是哪个提交引入了这个缺陷」
- **回归测试套件**（`test/run-tests.sh`）：55 个场景、520 项断言，覆盖行漂移、跨路径、merge 场景、符号抽取、四种验证方法、版本归属、版本维度判定、annotated/lightweight/混合 tag 与拓扑定序、merge 后的多发布线、cherry-pick、不同发布线的修复状态、UNKNOWN 缺口与回归、多路径判定、判据三态、自动判据 HEURISTIC_ONLY、多路径独立基线与路径绑定判据、merge revert mainline、判据超时（含判据脚本退出码透传、实际经过时间与小 sleep 回退）、头文件/构建文件/revert 取证、用户工作区与暂存区保护、私有仓库、脚本健壮性、可移植性、CI/文档/版本/安全契约、完整分析报告文档一致性、报告骨架预填
- **安装器安全回归测试**（`test/installer-safety.ps1`）：48 项断言，覆盖危险目标拒绝、安装标记校验、PATH 生命周期、幂等与 AllUsers 作用域
- **可移植性断言**：禁止 `sed -i`（BSD sed 语义不同）、禁止 `bisect run bash -c`（引号嵌套）、禁止变量引用紧跟多字节字符（bash 3.2 误判变量名）
- **CI 失败诊断**：回归测试失败时自动输出平台环境（uname / git / bash / sed / awk 版本）与失败断言，不用再靠反复重跑猜
- **开源文档**：中英文 README、DESIGN.md（设计取舍与被否决方案）、SECURITY.md（威胁模型与信任边界）、CONTRIBUTING.md、CODE_OF_CONDUCT.md
- **CI**：Linux / macOS / Windows 三平台回归测试 + shellcheck + 仓库自检 + Node.js CLI 三平台测试 + engines 契约检查 + 安装器安全回归

### Fixed

- **自动判据把“代码发生变化”当成“缺陷已修复”（P1）**：仅给 `--path` 时，旧实现比较首个路径的代码片段，片段不同即判 GOOD，可能输出确定 `FIX_VERSION`。现在每个版本只报告 `UNCHANGED` / `CHANGED`（不可读为 `UNKNOWN`），逐版本状态保持 `UNKNOWN`，输出 `ATTRIBUTION_STATUS=HEURISTIC_ONLY`、`AUTO_CRITERION=HEURISTIC_ONLY`、`AUTO_TABLE`、`AUTO_EARLIEST_CHANGED`，不输出 `FIX_VERSION`；必须使用显式判据或 `--run-cmd` 才能给出 `VERIFIED_*`
- **多路径自动判据复用一个代码基准（P1）**：旧实现只从 `${PATHS[0]}` 提取基线，却用它比较所有路径。现在按路径分别保存基线与行范围，并新增 `--range-path PATH=S,E`；文件删除/重命名/不可读时判为 `UNKNOWN`，不视为 GOOD
- **`--missing` 被错误应用到每个路径（P1）**：旧实现要求每个 `--path` 都包含缺失内容，导致 `--pid a.c --path include/foo.h --missing FOO_MACRO` 永远判 BAD。现在全局 `--missing` 表示“任一候选路径出现即满足”（坏版本中所有路径都不含才有效）；新增 `--missing-path PATH=TEXT`、`--contains-path PATH=TEXT`、`--sym-path PATH=SYM` 把判据绑定到指定路径，多路径多判据按 AND 聚合；部分 GOOD + 部分 UNKNOWN 得到 UNKNOWN
- **merge commit 反向验证缺少 mainline（P2）**：方法 C 对 merge commit 直接 `git revert --no-commit` 必然失败。现在默认 `git revert -m 1`（first-parent，与方法 B 的 `git show -m --first-parent` 一致），支持 `verify.sh --mainline N`，越界或无法确定时输出 `inconclusive`；revert 冲突仍为 `inconclusive`
- **超时按固定 tick 数计算导致跨平台偏差（P2）**：旧实现假设每次 `sleep 0.2`，在不支持小数 sleep 的平台退化为 1 秒后 `--timeout 60` 实际变成 300 秒。现在用 Bash 内建 `SECONDS` 按实际经过时间判断截止；小数 sleep 不可用时仍接近设定时限；进程组终止失败时降级终止组长并输出诊断
- **CI 的 node-cli job 在 Windows 使用默认 pwsh 执行 Bash 脚本（P1）**：为 `node-cli` 增加 `shell: bash`，并对 workflow `on` 键加引号避免 YAML 1.1 解析歧义
- **Bash 最低版本与安全边界文案不一致（P2）**：`lib.sh` 与 `bin/cli.js` 的 bash 4+ 声明统一为 bash 3.2+；`acquire.sh` 注释删除“零外发”等绝对化表述，文档明确 `--offline` 只关闭 Git 网络协议与代理并跳过 fetch，不是操作系统级隔离，且不能限制 `--run-cmd` 继承权限、环境与网络
- **Skill 输入契约把出错代码路径当作必需（P3）**：`SKILL.md`、`README.md`、`README_EN.md` 将代码路径改为建议输入；缺失时先从日志/堆栈抽符号，再做符号搜索、全仓 pickaxe、跨路径扩散与 blame，找不到时明确说明证据不足并降级
- **版本号与测试计数契约**：以仓库实际的 `package.json` 版本（当前 0.1.5）为唯一基准，校验 plugin.json、README/README_EN 徽章与 install.ps1 元数据一致；场景数与断言数以实际测试运行结果更新

- **annotated tag 在版本序列中被丢弃（P0）**：旧 `list_tags` 使用 `%(objectname)` 作为 tag 的 commit，annotated tag 返回的是 tag 对象 SHA，后续 `merge-base --is-ancestor` 失败，导致 annotated tag 被排除在 `anchor.sh` / `version_bisect.sh` 的版本序列之外。现改为按 objecttype 解引用到 `^{commit}`，并新增 annotated / lightweight / 混合 / tagger date 与拓扑相反 / 同 commit 多 tag / 非 commit 对象 tag 的回归场景
- **发布线判断使用普通祖先关系（P0）**：`same_release_line` 之前用 `merge-base --is-ancestor`，维护分支合入主干后会被错误并入主线。现改为 first-parent 祖先判断，主干与维护分支分别计算归属
- **BAD → UNKNOWN → GOOD 输出确定 FIX_VERSION（P0）**：旧实现找到首个 GOOD 即输出，忽略中间的 UNKNOWN。现要求从坏版本到首个 GOOD 之间全部为 VERIFIED_BAD；否则输出 `ATTRIBUTION_STATUS=UNKNOWN_GAP`、`FIX_VERSION_RANGE` 与 `UNKNOWN_GAP`，不输出 `FIX_VERSION`
- **不假设缺陷永不回归**：逐版本判定不再在首个 GOOD 处提前停止；GOOD 之后出现 VERIFIED_BAD 时标记 `REGRESSION`，不输出唯一 `FIX_VERSION`
- **版本序列按 creatordate 排序**：tagger date 与拓扑顺序相反时应仍按提交拓扑排序；现版本序列完全由 first-parent 拓扑决定，creatordate 仅用于展示
- **输入与网络边界加固**：以 `-` 开头的 ref/URL 被拒绝；`acquire.sh` 限制远程协议，并在 clone 参数前加 `--`；`--offline` 文案明确其只关闭 Git 网络协议与 fetch，不是操作系统级隔离
- **信号中断清理**：`dr_exec_with_timeout` 记录活动判据进程组，`verify.sh` / `version_bisect.sh` 的 trap 在 SIGINT/SIGTERM 时终止进程组并清理活动 worktree 与临时目录
- **文档与实现不一致**：README / README_EN 版本徽章统一为 package.json / plugin.json 的 0.1.0；Bash 最低版本统一为 3.2+；三态状态名、版本归属算法与脚本选项同步到中文英文文档；`SKILL.md` 与 references 去重并减少重复警告与过度解释
- **bisect 判据脚本丢失退出码（P0，macOS 上方法 A 完全失效）**：verify.sh 曾为"无 coreutils timeout 的平台"内联一份回退实现，它把判据的真实退出码丢掉了（`wait ... || true`），rc 停在初始化值 125 —— 于是**判据返回 0 或 1 都被当成跳过**。macOS 没有系统级 `timeout`，走的正是那条分支：方法 A 的 bisect 把每个提交都跳过，永远得不出结论。而当时的测试全绿 —— 本机与 Linux CI 都有 timeout 走另一条分支，macOS CI 没跑过。修复：criterion.sh **复用 lib.sh 的 `dr_run_criterion`**（退出码经 rc_file 传递），只有一条执行路径，不再有平台分叉；并新增针对性断言（直接验证生成的判据脚本对 0/1/42/超时四种输入的退出码透传）
- **超时参数校验口径不一致**：`--timeout abc` 报错退出，而环境变量 `DR_CRITERION_TIMEOUT=abc` 却被静默忽略、跑满默认 300 秒 —— 用户以为设了 10 秒实际跑满 300 秒，比报错更难察觉。现在两条路径都**报错**，且错误信息指明来源（`--timeout` 还是环境变量）
- **`kill_process_group` 无条件补杀组长**：注释说"进程组 kill 失败时的保险"，实现却无论成败都再杀一次组长。组 kill 成功后组长已收到信号，重复发送没有意义；且 PID 被系统回收复用时存在误杀无关进程的理论窗口。改为只在组 kill 真正失败时才退化杀组长
- **bisect 全部提交被跳过时误报"方法 A 通过"**：git 在所有提交都被跳过时输出 `The first 'bad' commit could be any of:` —— 它的措辞里同样含有 `first 'bad' commit`，会被解析 first bad commit 的正则误匹配成"成功定位到"。判据超时时必然触发（全部跳过），结论会变成"方法 A 通过"，而实际上**什么都没验证** —— 一个基于超时假象的假结论。现在先识别"全部被跳过"这种情况，判为 `inconclusive`
- **多路径 `--fixed` 只查第一个文件**：`inspect.sh` 与 `verify.sh` 的「已修复代码行落点」原来只取 `${PATHS[0]}`（与 `version_bisect.sh` 的多路径 bug 同类）—— 修复落在第二个文件里时这一节整段为空，而那是判定「强候选」最直接的证据，丢掉它等于把强候选降成弱候选。改为遍历全部路径；`verify.sh` 里跨文件累计判定（修复行在**任一**候选路径出现、且在**所有**父路径里不出现才算落点）
- **位置参数 `-` 被当成未知参数**：`version_bisect.sh repo v1.0.0 -` 会被 `-*)` 分支拦下。补单独处理（与 `anchor.sh` 一致）
- **npm 安装器卸载后留下指引**：`cli.js` 里残留了一个旧的 `uninstall()` 函数定义，覆盖了新实现，导致各 harness 指令文件里的标记段没有被清除。删除重复定义，并补回归断言
- **版本归属跨分支误选（P0）**：`previous_tag` 原来用 `git tag --no-contains --sort=-creatordate | head -1`，会把**其它分支**上的 tag 当成当前发布线的上一个版本 —— stable-1.0 分支上的 backport 修复会得到 `v2.0.0` 这种只在 main 上存在的版本作为升级建议。改为分支感知算法：按 first-parent 拓扑链把 tag 分组成发布线，线内用祖先关系定序（**不用时间戳**），跨线不比较；多线时分别给出归属并显式标记歧义
- **「首次含修复版本」取反（P0）**：first-parent 序列是「新→旧」，原来取第一个命中 = **最新**的含修复版本。修复落在中间版本时会把 v2.0.0 说成"修复版本"，而真正修好的是 v1.1.0。改为取最后一个命中（最早的），并重写「上一个含缺陷版本」的计算
- **多路径判定提前返回（P0）**：`version_bisect.sh` 在第一个路径检查后就 `return`，多路径时后续文件根本没检查 —— `src/a.c` 不含缺陷特征就会把仍有缺陷的版本误判成已修复。改为遍历全部路径再汇总（任一路径仍含缺陷 = BAD）
- **判据命令失败被当成"修好了"（P0）**：`--run-cmd` 原来把任意非零退出码解释为 GOOD —— `make test` 因缺编译器/依赖缺失而失败，会被如实报告成"这个 bug 在 vX.Y.Z 修好了"。改为三态：0=BAD / 1=GOOD / 125=UNKNOWN，其余退出码一律 UNKNOWN；`version_bisect.sh` 与 `verify.sh` 使用完全一致的约定
- **判据命令被重复执行**：判定跑两遍（算 `FIX_VERSION` 一遍、生成 `VERSION_TABLE` 一遍），`--run-cmd` 会把用户的构建命令重复执行。改为每个 tag 只判一次，结果写 TSV 缓存，三处输出读同一份
- **文件不可读被当成已修复**：文件被删除/重命名/对象读不出来时，原来等同于"缺陷已消失"。现在判为 `UNKNOWN` —— 文件没了不代表缺陷没了
- **`--run-cmd` 与静态判据混用语义不明**：两者对"已修复"的定义不同（命令退出码 vs 内容比对），混用会让 `FIX_VERSION` 的含义取决于实现细节。现在直接报参数错误，而不是静默忽略其中一部分
- **判据无效时退回自动判据（P0）**：给了无效的 `--sym`（坏版本里不存在）时，判据被忽略后自动判据接管，输出一个看似确定、实际毫无依据的 `FIX_VERSION`。现在显式判据全部无效时**报错退出**，不退回自动判据
- **`--keep` 打印"已保留"但实际已删**：`verify.sh` 的 `cleanup()` 先 `worktree remove` 再检查 KEEP。改为统一管理 worktree 生命周期（先判断再删除），方法 A 与方法 C 共用同一套 EXIT/INT/TERM 清理逻辑；保留时输出完整路径与可复制的清理命令
- **`git bisect start` 参数方向**：`bisect start "$BB" "$AA"` 之前是对的，但判据脚本没有把三态翻译成 git 的语义。补上翻译层：UNKNOWN → git 的"跳过"（exit 125），否则"编译器没装"会被当成"这个提交修好了"
- **sibling-path 通道的 Tab 过滤失效**：`grep -v -F "$p\t"` 里双引号中的 `\t` 不转义成 Tab，目标文件根本没被排除（权重虚高，还可能把噪声提交顶上来）；且整个解析链不抗空格/换行文件名。改用 `git log -z` 的 NUL 分隔输出 + awk 精确比较
- **安装器可能删除整个磁盘（P0）**：`install.ps1 -Target C:\` 之后执行 `.\install.ps1 -Target C:\ -Uninstall` 会递归删除整个盘。安装与卸载现在都做路径校验：磁盘根目录、用户主目录、Windows 系统目录、Program Files、ProgramData、源码仓库本身/父目录/内部目录一律**硬失败**（不做"警告后继续"），并解析符号链接与 Junction 堵住绕过
- **卸载可能删掉用户的目录**：`Remove-Item -Recurse -Force` 之前只检查"目录是否存在"。现在必须校验 `.install-info.json`：标记缺失、损坏，或其中的 `targetDir` 与实际目录不符时**不删**，只提示
- **卸载时读不到安装元信息**：旧流程先删目录再读 `.install-info.json`，元数据已经没了，无法判断 PATH 归属。改为先读元信息、再处理 PATH、最后删目录
- **PATH 清理用错目录**：卸载时按**当前**探测到的 Git Bash 位置清理，而用户升级/移动 Git for Windows 之后那个位置已经变了。改为按安装元信息里的**原始** `bashBinDir` 清理
- **`AllUsers` 静默改用户级 PATH**：AllUsers 装到 ProgramData 却改当前用户的 PATH（那不是"所有用户"的配置）。改为不改任何 PATH，并给出由管理员配置机器级 PATH 的指引
- **安装中途失败留下半安装状态**：改为先在临时目录 staging 全部准备成功再搬到正式目录
- **Node.js 版本契约不一致（P0）**：`package.json` 声明 `"node": ">=14"`，但 `bin/cli.js` 用了 `fs.cpSync`（Node 16.7.0 才引入）—— 用户满足 engines 声明却装完就崩。改为 `>=16.7.0`，并在 CI 里加 engines 契约检查（最低版本实跑 + 与实际 API 对齐）
- **npm 安装器的 git/bash 检测永远失败**：把 `"git --version"` 拼成一个字符串传给 `spawnSync`，非 Windows 平台上会被当成**可执行文件名**（而不是命令 + 参数），结果永远是"找不到命令"。改为命令 + 参数数组，并处理 `result.error` 与退出码
- **npm 安装器卸载无保护**：`rmrf(SKILL_DIR)` 不做任何校验。现在只删有有效 `.install-info.json` 标记的目录，安装时写入标记
- **macOS CI：变量引用紧跟多字节字符导致脚本中断（P0）**：bash 3.2（macOS 系统自带）在 `set -u` 下会把变量名后面紧跟的多字节字符的首字节当作变量名的一部分 —— `"$RC）"` 被解析成未绑定的 `RC<乱码>`，脚本立即退出。全部改为 `${VAR}` 显式定界，并新增一条断言扫描全部脚本防止复发
- **macOS CI：`python` 命令不存在**：macOS 只有 `python3`（没有 `python`），测试里的符号抽取与编译检查全部失败。改为探测 `python3` → `python`，`extract_symbols.py` 的 shebang 也改成 `python3`；没有 python 时相关检查跳过而非误报失败
- **macOS CI 回归测试失败**：测试用 `sed -i` 改 fixture 文件，而 BSD sed（macOS）的 `-i` 把下一个参数当备份后缀、替换文本里的 `\n` 也不解释为换行 —— 守卫行被写成字面 `\n`，行漂移场景的 fixture 构造失败。改用 `awk` 重写文件（Linux 上输出与原实现逐字节一致）。同时给 `git bisect run` 的判据改走脚本文件，避开 git 内部 `/bin/sh -c` 拼接导致的嵌套引号在 macOS 的 bash 3.2 POSIX mode 下被吃掉
- **CI Shellcheck 步骤失败（45 处 warning）**：`--severity=warning` 下 SC1007/SC2034/SC2164/SC2046 全部修复。顺带修复测试汇总的「失败场景」永远为空 —— `FAILED_NAMES` 从未写入，现由 `mark_done` 在每个场景收尾时记录
- **`git describe` 被误当作"修复版本"（P0）**：`git describe --tags --abbrev=0 <fix>` 返回**最近的上游 tag**，修复落在两个 tag 之间时它给出**上一个** tag —— 那个还带着 bug 的版本。回答"在哪个版本修好的"时这是错的。现改为遍历所有 tag、取**最早包含**该 commit 的那个，并同时给出「上一个仍含缺陷的版本」
- **版本维度判据全部无效时静默输出错误结论（P0）**：`--sym`/`--contains` 全部被校验忽略后，`check_version` 对每个版本都返回"已修复"，输出 `FIX_VERSION=v1.0.0`（而 v1.0.0 明明还有 bug）。现改为报错退出并给出判据的正确用法
- **自动判据误判（P0）**：修复只改文件中部时，`#include` 等稳定行永远存在，"内容存在性"判定永远返回"仍有 bug"。曾改为比较坏版本片段与各版本内容；后续进一步限制其结论权限，自动比较只报告 `UNCHANGED` / `CHANGED`（`HEURISTIC_ONLY`），不再把差异当作已修复（见上方第二轮条目）
- **anchor 版本序列混入问题版本之前的 tag**：`TAG_SEQUENCE` 应从问题版本开始，v0.9.0 这类历史 tag 不应出现
- **版本归属日期误用 commit author date**：cherry-pick / backport 保留原 author date，会排错位。改用 **tag 的 creatordate**；同时 `first_containing_tag`/`previous_tag` 改用 `git tag --contains/--no-contains --sort=creatordate` 一条命令替代逐 tag 循环（annotated tag 实测通过）
- **blame 行漂移导致的归属错位（P0）**：初版拿问题版本的行号筛修复版本的 blame，修复提交因此拿不到分、噪声提交反而拿分。改为**内容锚定** —— 把报错区的行内容逐行在修复版本中定位，得到锚定区间后再判定归属。同时覆盖"改写报错行"和"在报错行前插入守卫"两种修复形态
- **修复不在报错文件里时全部通道哑火**：新增跨路径扩散通道（通道 6），避免在候选集为空时直接投降
- **bisect 判据方向写反**：初版文档写"报错出现 → 非 0 退出 = bad"，与 bisect 语义相反，会得到看似通过实则无意义的结论。现统一为"触发条件仍在 → exit 0"，并让方法 C 与之一致
- **版本维度判据未校验**：`--contains` 给了坏版本中不存在的内容、`--missing` 给了坏版本中已存在的内容时，会得到错误的 `FIX_VERSION`。现主动校验并警告
- **verify.sh 输出标签歧义**：`--B` 锚点与计算出的版本归属都叫"修复版本"。现区分「好版本（用户锚点）」与「修复版本（首次包含修复的发布版本）」
- **verify.sh 死代码**：`TIMEOUT_BIN` 赋值后从未使用，已移除
- **collect.sh 性能（Windows）**：每候选 2 条富化命令 × 全部候选 ≈ 26s（20 候选实测）。现按候选缓存短 hash 解析、只对 Top-10 候选做版本/分支富化（`DR_TOPN` 可调）
- **`set -e` 杀死管道消费者**：`read` / `grep -oF` 无匹配返回非 0 时，脚本在管道下游被终止。`record_log` / `occ` 等函数补 `return 0` 保护；`in_range` 改为返回全局变量而非返回码
- **`git rev-list --count` 参数顺序**：`--count -- path A..B` 是无效语法，导致限定路径时候选数恒为 0
- **git 2.55 bisect 输出解析**：输出格式为 `is the first 'bad' commit`（带引号），原正则未兼容
- **临时 worktree 泄漏**：方法 A 与方法 C 的 `trap ... EXIT` 相互覆盖，方法 A 的 worktree 未被清理
- **`--kind greps` 契约错误**：输出与 `--kind syms` 完全相同（都是泛符号），现已改为专供 commit message 搜索的关键词（issue 号 / CVE / 关键短语）
- **`--grepfile` 缺失**：`extract_symbols.py --kind greps` 的输出没有入口送进 collect 的 message 搜索，管线不闭合
- **`--range` 是死参数**：`verify.sh` 解析了但从未使用，现已接入 —— 对比父提交与候选提交中报错区的内容，内容未变则判定该提交与报错无关
- **issue 号被当注释丢弃**：`--grepfile` 读取时以 `#` 开头的行被过滤，但 `#42` 是 issue 号不是注释
- **跨路径通道的文件名提取错误**：`git log --name-only` 的 subject 行被误当作文件名
- **文档错误**：`-G` 是 POSIX ERE（扩展正则），括号必须转义；原文档写成 BRE

### Changed

- **定位从"只找 commit"扩展为"先定版本、再定 commit"**：主场景是"这个 bug 在哪个版本修好的"。新增阶段 1.5 在版本轴上粗筛，再在收窄后的区间做提交轴细查
- **版本归属改为分支感知 + 拓扑定序**：见上方 Fixed 条目。`inspect.sh` / `verify.sh` 的输出在多发布线场景下会多出「发布线 N」明细与歧义提示
- **`version_bisect.sh` 的 `VERSION_TABLE` 取值从 `broken`/`fixed` 改为 `BAD`/`GOOD`/`UNKNOWN`** —— 需要显式区分"无法判断"这个第三种状态
- **npm 包的最低 Node 版本从 14 提到 16.7.0**：与实际使用的 `fs.cpSync` 对齐
- **Windows 安装器新增目标目录安全校验**：见上方 Fixed 条目。`install.ps1` 与 `bin/cli.js` 现在都会拒绝危险目标
- **skill 本体移到仓库根目录**（从 `.claude/skills/defect-resolution/`）：仓库既可作为 plugin 安装，也可整仓 clone 到 `~/.claude/skills/` 当普通 skill 用，与其它开源 skill 布局一致。同步更新 `test/run-tests.sh`、`ci.yml`、issue 模板、README 中英、CONTRIBUTING；移动后 94 项回归断言全部通过
- **仓库地址更新**：`yanshuai/defect-resolution` → `yanyan2015/defect-resolution`（plugin.json、README 中英、SECURITY、CONTRIBUTING、issue/PR 模板）。版权署名保留原名
- **`actions/checkout` v4 → v5**：GitHub Actions 运行器弃用 Node 20、默认改用 Node 24，v5 起原生运行在 node24 上。仓库自身代码（bash/python）与 Node 无关，不受运行器升级影响
- 证据模型区分**权重**（决定候选排序）与**可信度**（决定结论定级），二者不再混用
- 候选排序改用加权证据表，取代原先的简单计数
- `collect.sh` 输出格式改为 `CAND|short|full|weight|证据数|日期|标题|分支`（机器可读）
- `anchor.sh` 支持修复版本传 `-` 进入降级模式
- 所有写操作（bisect / revert / checkout）统一隔离在临时 worktree 中

### Added（Windows）

- **`install.ps1`**：Windows PowerShell 5.1+ 安装脚本
  - 定位 Git Bash（PATH / 常见安装路径 / 注册表三条路）
  - 复制 skill 文件到目标目录（幂等，重复运行覆盖而非堆副本）
  - 把 Git Bash 目录加入用户 PATH，并记录是否由本脚本添加 —— 卸载时只移除自己加的，不误删用户原有配置
  - 跑**真实冒烟测试**：建临时仓库 → 走完取证管线 → 验证产出候选
  - 写 `.install-info.json` 记录环境
  - 参数：`-Target` / `-Scope User|AllUsers` / `-NoPath` / `-Uninstall`
  - **UTF-8 BOM**：Windows PowerShell 5.1 用 ANSI 读取无 BOM 的 .ps1，中文注释直接导致语法错误。文件以 BOM 形式提交；`.gitattributes` 里注明不用 `working-tree-encoding=UTF-8-BOM`（它会在 checkout 时剥掉 BOM）
  - **不用 `bash -lc "..."` 内嵌引号** —— 含分号的参数会被提前解释。改为 `bash <script> <args...>`，脚本写临时文件
- **CI 的 Windows 安装器 job**：安装 → 校验文件 → 跑已安装的脚本 → 卸载
