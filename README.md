<p align="center">
  <b>简体中文</b> | <a href="README_EN.md">English</a>
</p>

<p align="center">
  <h1>Defect Resolution</h1>
  <b>确认开源软件在某个版本上的 bug，是在哪个版本、哪次提交解决的</b>
</p>

<p align="center">
  <a href="package.json"><img src="https://img.shields.io/badge/version-0.1.5-blue?style=flat-square" alt="Version 0.1.5" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-yellow?style=flat-square" alt="MIT License" /></a>
  <img src="https://img.shields.io/badge/git-2.20%2B-F05032?style=flat-square&logo=git&logoColor=white" alt="Git 2.20+" />
  <img src="https://img.shields.io/badge/python-3.8%2B-3776AB?style=flat-square&logo=python&logoColor=white" alt="Python 3.8+" />
  <img src="https://img.shields.io/badge/shell-Bash%203.2%2B-4EAA25?style=flat-square" alt="Bash 3.2+" />
  <img src="https://img.shields.io/badge/node-16.7%2B-5FA04E?style=flat-square&logo=node.js&logoColor=white" alt="Node 16.7+" />
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Windows-supported-0078D4?style=flat-square" alt="Windows supported" />
  <img src="https://img.shields.io/badge/macOS-supported-000000?style=flat-square" alt="macOS supported" />
  <img src="https://img.shields.io/badge/Linux-supported-FCC624?style=flat-square" alt="Linux supported" />
</p>

<p align="center">
  <a href="#安装"><img src="https://img.shields.io/badge/Claude%20Code-supported-D97757?style=flat-square" alt="Claude Code supported" /></a>
  <a href="#安装"><img src="https://img.shields.io/badge/Codex-supported-000000?style=flat-square" alt="Codex supported" /></a>
  <a href="#安装"><img src="https://img.shields.io/badge/Gemini-supported-4285F4?style=flat-square" alt="Gemini supported" /></a>
  <a href="#安装"><img src="https://img.shields.io/badge/GitHub%20Copilot-supported-24292F?style=flat-square" alt="GitHub Copilot supported" /></a>
  <a href="#安装"><img src="https://img.shields.io/badge/Qwen%20Code-supported-615CED?style=flat-square" alt="Qwen Code supported" /></a>
  <a href="#安装"><img src="https://img.shields.io/badge/Kimi%20Code-supported-111111?style=flat-square" alt="Kimi Code supported" /></a>
  <a href="#安装"><img src="https://img.shields.io/badge/DeepSeek%20Harness-supported-4D6BFE?style=flat-square" alt="DeepSeek Harness supported" /></a>
  <a href="#安装"><img src="https://img.shields.io/badge/OpenCode-supported-141414?style=flat-square" alt="opencode supported" /></a>
  <a href="#安装"><img src="https://img.shields.io/badge/Hermes%20Agent-supported-7C3AED?style=flat-square" alt="Hermes Agent supported" /></a>
</p>

<p align="center">
  <a href="#快速开始">快速开始</a> &nbsp;·&nbsp;
  <a href="#它解决什么问题">解决什么问题</a> &nbsp;·&nbsp;
  <a href="#适用场景与价值">适用场景与价值</a> &nbsp;·&nbsp;
  <a href="#工作原理">工作原理</a> &nbsp;·&nbsp;
  <a href="#输入契约">输入契约</a> &nbsp;·&nbsp;
  <a href="#输出">输出</a> &nbsp;·&nbsp;
  <a href="#脚本参考">脚本参考</a> &nbsp;·&nbsp;
  <a href="#证据模型">证据模型</a> &nbsp;·&nbsp;
  <a href="#已知局限">已知局限</a> &nbsp;·&nbsp;
  <a href="#参与贡献">贡献</a>
</p>

---

## 快速开始

把 skill 装进 Claude Code，然后给它**报错信息**与**版本区间**；**出错的代码路径**最好一起提供，缺失时 skill 会先从日志/堆栈抽符号并搜索定位，不会直接拒绝取证。

### 安装

<details open>
<summary><b>npm（跨平台，一步到位）</b> —— 推荐</summary>

```bash
# 无需全局安装，npx 直接跑安装器
npx @yanyan2015/defect-resolution install

# 或先全局安装，再运行安装命令（全局命令名是 defect-resolution）
npm install -g @yanyan2015/defect-resolution
defect-resolution install

# 卸载
defect-resolution uninstall
```

安装器把 skill 文件复制到 `~/.claude/skills/defect-resolution`，并检查 `git` / `bash`
是否可用（只提示，不联网、不改 PATH）。重启 Claude Code 后生效。

> npm 安装器需要 **Node.js 16.7+**（用到 `fs.cpSync`）。
> 卸载时只会删除带有效安装标记的目录 —— 目录里的用户数据不会被误删。

> npm 包尚未发布时（registry 里查不到该包名），直接从 GitHub 装：
> `git clone https://github.com/yanyan2015/defect-resolution.git ~/.claude/skills/defect-resolution`

</details>

<details>
<summary><b>其它 agent：Codex / Gemini / Copilot / Qwen / Kimi / DeepSeek / opencode / Hermes</b></summary>

本工具是一个 **skill**（一份 markdown + 一组脚本），不是 MCP server。
接入方式是**文件**：skill 目录 + 各 agent 的指令文件，不写进程配置。

```bash
# 自动探测本机装了哪些 agent
npx @yanyan2015/defect-resolution install

# 全部安装
npx @yanyan2015/defect-resolution install --target=all

# 指定 agent
npx @yanyan2015/defect-resolution install --target=codex,gemini

# 看支持哪些、落点在哪
npx @yanyan2015/defect-resolution list
```

| Harness | `--target` id | 落点 |
|---|---|---|
| Claude Code | `claude` | `~/.claude/skills/defect-resolution` + `~/.claude/CLAUDE.md` |
| Codex CLI | `codex` | `~/.codex/AGENTS.md` |
| Gemini CLI | `gemini` | `~/.gemini/GEMINI.md` |
| Qwen Code | `qwen` | `~/.qwen/QWEN.md` |
| Kimi Code | `kimi` | `~/.kimi-code/AGENTS.md` |
| DeepSeek Harness | `dsh` | `~/.dsh/AGENTS.md` |
| opencode | `opencode` | `~/.opencode/AGENTS.md` |
| Hermes Agent | `hermes` | `~/.hermes/AGENTS.md` |
| GitHub Copilot | `copilot` | 当前项目的 `.github/copilot-instructions.md`（**没有全局位置**，需显式 `--target=copilot`） |

指令文件里的内容用 `<!-- defect-resolution:begin/end -->` 包起来：
**重复安装不会重复追加**；**卸载只移除这一段**，你在同一文件里写的其它内容原样保留。

</details>

<details>
<summary><b>Windows（PowerShell）</b></summary>

```powershell
# 在仓库目录下
.\install.ps1

# 可选参数
.\install.ps1 -Scope AllUsers     # 为所有用户安装（需管理员）
.\install.ps1 -Target "D:\tools\dr" # 装到指定目录
.\install.ps1 -NoPath             # 不改 PATH
.\install.ps1 -Uninstall          # 卸载
```

安装脚本会：定位 Git Bash → 复制 skill 文件 → 把 Git Bash 目录加入用户 PATH →
跑一遍**真实冒烟测试**（建临时仓库、走完取证管线）→ 报告结果。

**前置要求**：Git for Windows（自带 Git Bash）。没有的话脚本会明确提示并给出下载地址。
Python 是可选的，只影响 `extract_symbols.py` 符号抽取器。

> ⚠️ 执行策略：若提示"禁止运行脚本"，先执行
> `Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned`

**目标目录的安全限制**：`-Target` 可控，而卸载会对它做递归删除，所以安装与卸载
**都**会先校验目标路径。以下目标一律**拒绝**（硬失败，不做任何改动）：

| 目标 | 结果 |
|---|---|
| 磁盘根目录（`C:\`） | ❌ 拒绝 |
| 用户主目录本身 | ❌ 拒绝 |
| Windows 系统目录 / `Program Files` / `ProgramData` | ❌ 拒绝 |
| 源码仓库本身 / 其父目录 / 其内部目录 | ❌ 拒绝 |
| 通过符号链接或 Junction 绕过的上述路径 | ❌ 拒绝 |

卸载还有第二道防线：目标目录里必须存在**有效的** `.install-info.json`，
否则**不删**，只提示 —— 不会因为"目录里有个同名文件"就把你的数据删掉。
`PATH` 只移除**本工具自己添加**的那一条，用户自己配的保留。

</details>

<details>
<summary><b>macOS / Linux</b></summary>

```bash
# 作为 skill 安装
git clone https://github.com/yanyan2015/defect-resolution.git ~/.claude/skills/defect-resolution

# 或作为 Claude Code plugin 安装
claude plugin install yanyan2015/defect-resolution
```

需要：`git` 2.20+、`bash` 3.2+；`python` 3.8+ 可选（用于符号抽取器）。

</details>

<details>
<summary><b>Windows（Git Bash）</b></summary>

```bash
git clone https://github.com/yanyan2015/defect-resolution.git ~/.claude/skills/defect-resolution
```

或直接用上面的 `install.ps1` / `npx @yanyan2015/defect-resolution install`（后者会一并做依赖检查）。

</details>

### 使用

装好之后直接说：

```text
帮我确认这个 bug 是在哪个版本、哪次提交修好的：

仓库：https://github.com/curl/curl.git
问题版本：v8.4.0
修复版本：v8.5.0
报错：
  src/lib/curl_easy.c:1204: warning: implicit declaration of function 'Curl_getdate'
  src/lib/transfer.c:88: error: 'conn->bits.close' undeclared
出问题的地方：src/lib/transfer.c 第 80-95 行
```

Defect Resolution 会输出：

```markdown
## 结论
- **修复 commit**：`a1b2c3d4`（`transfer: fix connection reuse after TLS renegotiation`）
- **修复版本**：v8.4.1（首次包含该修复的发布版本，2026-01-14）
- **缺陷版本**：v8.4.0（最后一个仍含此缺陷的发布版本）
- **所属分支**：main
- **可信度**：高 —— 强候选唯一 + 真实 bisect 通过 + message 关联 issue #9876

## 证据链
1. 版本锚点：问题版本 c1f23bc（v8.4.0），修复版本 d4e5f6a（v8.5.0），候选范围 412 个 commit
   - 版本序列：v8.4.0 → v8.4.1 → v8.5.0（修复落在其中 v8.4.1）
2. 定位依据：
   - blame：v8.4.1:src/lib/transfer.c:88 归属 a1b2c3d4（父版本中该行归属 9f8e7d6）
   - pickaxe：`git log -S'close'` 命中 a1b2c3d4；`-G'bits\.close'` 命中 a1b2c3d4
   - -L：80,95:src/lib/transfer.c 变更历史中的 a1b2c3d4
3. 语义筛选：diff 把 `conn->bits.close` 的写入移入 `Curl_conn_shutdown()`，
   修复了 reuse 路径上未初始化位的读取
4. 交叉验证：
   - 方法 A（真实 bisect）：first bad commit = a1b2c3d4 ✓
   - 方法 B（父提交对比）：父提交中该位未初始化；候选提交中已初始化 ✓
   - 方法 C（反向验证）：revert 后触发条件重建 ✓
5. 版本归属：首次包含该修复的发布版本 v8.4.1；上一个仍含缺陷的版本 v8.4.0
```

> 注意：**修复不一定在用户说的那个"修复版本"上**。用户通常只知道「v8.4.0 有 bug，v8.5.0 好了」，而修复可能早在中间的 v8.4.1 就合入了。Defect Resolution 会在**版本维度**上逐个检查发布版本，先确定 bug 在哪个版本消失，再在那个更窄的区间里锁定具体提交。

### 也适用于非开源的本地代码

**非开源 ≠ 非 git。** 绝大多数私有项目使用 git，只是仓库不公开 —— 取证流程与开源场景完全一致，且全程本地进行：

```text
帮我确认这个 bug 是在哪个版本、哪次提交修好的：

仓库：D:\projects\my-private-service（本地 git 仓库）
问题版本：v2.3.0
修复版本：v2.4.0
报错：
  src/session.py:88: AttributeError: 'NoneType' object has no attribute 'get'
出问题的地方：src/session.py 第 80-95 行
```

私有仓库在本地取证，取证脚本自身不发起网络请求，也不会把代码、报错内容、commit message 发送到外部服务（用户通过 `--run-cmd` 提供的命令除外，它会继承当前权限、环境变量、代理与网络能力）。需要显式关闭 Git 网络协议与 fetch 时使用 `acquire.sh --offline`：它只约束 Git 自身的网络协议与代理并跳过 fetch，不是操作系统级网络隔离。

---

## 它解决什么问题

开源项目里，一个报错摆在面前时，真正的问题从来不是「怎么修」——而是**「这是谁、哪一次改动造成的，上游是在哪个提交修掉的」**。

你手上通常有：

- 一段报错日志 / 堆栈 / 编译错误
- 一个大概知道出问题的文件（或函数）
- 一个「已经好了」的版本或一段修好的代码

缺的是那条因果链。手工找的代价是：

| 手工做法 | 代价 |
|---|---|
| `git log --oneline` 翻几百条 | 修复常常被后续重构淹没，看不出来 |
| `git blame` 看某一行 | blame 显示的是「最后一次触碰」，可能是个格式化提交 |
| `git log -S<符号>` | 符号太常见时命中一堆，无关的排前面 |
| 读 diff 猜 | 读到最后只能靠"感觉像"，给不出可信度 |

Defect Resolution 把这件事变成一条**可复现、可审计、可交叉验证**的流水线：六条互补取证通道 → 加权证据表 → 语义分档 → 至少两种方法交叉验证 → 带可信度的结论。

它的输出不是"我觉得是这里"，而是**每一条结论都挂着产出它的那条命令**。

---

## 适用场景与价值

**覆盖主流 Linux 发行版**：CentOS、Ubuntu、openEuler、AnolisOS、UOS、KylinOS等桌面与服务器系统均在支持范围内。当某个系统上运行的开源软件找不到对应的源码时，通常也能在开源社区里找到替代 —— 同一版本的 RPM 软件包，在这些系统之间的源码几乎完全一致，差异只在包文件后缀。也就是说，**从任何一个发行版的源码包出发，都能归因到上游的修复提交**。

**它为两类使用者省下真金白银：**

| 使用者 | 能得到什么 |
|---|---|
| **开源软件的使用方**（企业 / 团队） | 遇到开源软件的报错时**自助定位补丁**：找到官方修复提交、确认该升级到哪个版本、把上游补丁 backport 到自己的版本 —— 不必为每个报错购买原厂咨询服务，降低研发投入与咨询支出 |
| **系统厂商**（OSV / 发行版维护者） | 显著提升售前、售后运维与技术支持团队的排障效率：报障进来后快速产出**问题分析报告**（修复版本 + 修复提交 + 证据链 + 解决机制），把研发级技术支持的成本压到最低 —— 让研发资源聚焦核心研发与更有价值的事情，而不是替一线支持逐个查 commit |

---

## 工作原理

```text
  阶段 0                 阶段 1                  阶段 1.5                阶段 2
  仓库就绪      ──▶    建立版本锚点      ──▶   版本维度判定     ──▶   定位变更历史
  ─────────────          ─────────────          ──────────────         ─────────────────
  本地/远程获取          A/B 解析成 commit     逐个发布版本检查        ① -L 行范围历史
  完整性体检              merge-base             "bug 还在吗？"         ② 两版 blame 对比
                        候选范围计数            → FIX_VERSION          ③ pickaxe -S/-G
                        版本序列               → 收窄取证区间         ④ 已修复代码反查
                                                                 ⑤ commit message
                                                                 ⑥ 跨路径扩散
                        │                          │                          │
                        ▼                          ▼                          ▼
  阶段 5                 阶段 4                  阶段 3
  解释机制       ◀──▶    确定性验证       ◀──▶    语义筛选
  ─────────────          ─────────────          ─────────────
  触发条件                A 二分(bisect)          强候选/弱候选/排除
  变更内容                B 父提交对比            ──▶ 确认闸门 ⏸
  消除机制                C 反向验证(revert)            （等你点头）
  反事实自检                D 版本归属                     │
                                                    ▼
                                              阶段 6 输出结论
```

几个关键设计：

**先定版本，再定提交。** 用户问的是"哪个版本修好的"，而发布版本序列是**离散的、可逐个检查的** —— 这是一个天然的粗筛粒度。先在版本维度上找到"bug 消失"的第一个版本，再在那个更窄的区间里做提交级取证。区间常常从几百个提交缩到个位数。

**版本归属按拓扑，不按时间戳。** annotated tag 先解引用到 commit；发布线由
**first-parent 拓扑链**确定，普通 `merge-base --is-ancestor` 会把 merge 进来的
维护分支错误并入主线。线内顺序由提交拓扑决定，tagger date 与拓扑相反、backport
晚打 tag 都不影响结果。修复进入多条发布线时分别计算各自的首次包含版本并标记歧义，
不跨线比较版本号。

**版本判定区分“已验证”与“无法判断”。** 逐版本结果使用 `VERIFIED_BAD`、
`VERIFIED_GOOD`、`UNKNOWN`；只有首个 `VERIFIED_GOOD` 之前全部为 `VERIFIED_BAD`
且之后没有 `VERIFIED_BAD` 时才输出 `FIX_VERSION`。`BAD → UNKNOWN → GOOD`、
`GOOD → BAD` 回归、缺少坏版本基线或多发布线分别由 `ATTRIBUTION_STATUS`
（`UNKNOWN_GAP` / `REGRESSION` / `NO_VERIFIED_BAD` / `NO_VERIFIED_GOOD` /
`MULTIPLE_RELEASE_LINES` / `HEURISTIC_ONLY`）标识，并给出 `EARLIEST_VERIFIED_GOOD`、
`LAST_VERIFIED_BAD`、`UNKNOWN_GAP` 与 `FIX_VERSION_RANGE`。

**执行深度分层。** 快速模式用于已知修复 commit 的解释任务；标准模式执行版本判定、
候选收集与静态验证；深度取证用于多候选、多发布线、merge / backport、跨文件或
需要正式分析报告的场景。三种模式共用同一套脚本与算法。

**行漂移免疫。** 报错里的行号属于**问题版本**；修复版本因为插入/删除行会整体位移。所以 blame 判定用**内容锚定**而不是行号筛选：把报错区的行内容逐行在修复版本里定位，得到锚定区间，再看区间内哪些行的归属提交落在候选范围内。这同时覆盖"改写报错行"和"在报错行前插入守卫"两种修复形态。

**证据加权而非计数。** 命中"已修复代码的原文行"（权重 5）远强于命中"同目录下另一个文件被改过"（权重 1）。排序反映的是证据强度，不是出现次数。

**无法判断就说无法判断。** 判据命令因环境问题失败、文件被重命名读不出来、
多条发布线无法确定用哪条、仅有自动代码比较 —— 工具输出 `UNKNOWN`、`HEURISTIC_ONLY` 或歧义标记，**不猜**。
一个基于环境故障的"已修复"结论比没有结论更糟糕。

**验证是硬性的。** 阶段 4 至少两种方法交叉验证，跑不了就明说"无法验证"并降级可信度 —— 不用推测填空。

**人机闸门。** 阶段 3 之后停下，把强/弱/排除三档摆给你看，等你确认再往下走。避免在错误候选上浪费构建和 bisect 的时间。

---

## 输入契约

| 输入 | 必需 | 形态 | 缺失时怎么办 |
|---|:---:|---|---|
| 报错信息 | ✅ | 完整日志 / 堆栈 / 编译错误 | — |
| 问题代码路径 | 建议 | `文件[:函数][:行范围]` | 从日志/堆栈抽符号并做符号搜索、全仓 pickaxe 与跨路径定位；仍无法定位则说明证据不足并降级 |
| 仓库 | ✅ | **本地目录**（开源仓库副本 / 私有项目）或 `https://…/owner/repo.git` | — |
| 问题版本 | 强烈建议 | tag / branch / commit / 本地 HEAD | 取修复 commit 的父提交 |
| 修复版本 | 建议 | tag / branch / commit | **可以不给** —— 省略或写 `-` 表示"不清楚是否已修复"，按仓库最新代码处理（见下方降级链） |
| 已修复代码 | 选填 | (a) 可解析的版本引用 (b) 文本片段 (c) 两者 | 见下方降级链 |
| 复现命令 | 选填 | 一行能在"坏"版本失败、在"好"版本成功的命令 → 使真实 `git bisect run` 可用 | 只做静态验证，可信度封顶「中」 |

**版本区间是主输入。** 典型场景给的是两个版本：「在 v1.2.0 报这个错，v1.3.0 就好了」。skill 会先在**版本维度**上逐个检查区间内的发布版本，确定 bug 在哪个版本消失，然后在那个更窄的区间里锁定具体提交。

**降级链**（缺输入时不干等，按此降级并在结论中标注）：

1. 只有修复代码文本 → 逐行 pickaxe 反查，这是最强信号（权重 5）
2. 只有修复版本 → 问题版本锚定为 `<fix>^`
3. 只有问题版本 → 修复版本取默认分支 HEAD，靠 pickaxe 定位
4. 仓库没有 tag（项目不打版本标签）→ 用分支或 commit 作为版本锚点，并在结论中说明"该仓库无发布标签，无法给出发布版本号，只能给出 commit 与分支"
5. 仓库历史不完整 → 先 `git fetch --unshallow`，否则明确标注可信度受限
6. **非 git 的代码目录** → 无法做版本归因（没有历史就没有证据链）。skill 会说明原因并给出三条出路，而不是硬凑一个结论

---

## 输出

默认输出固定四段式模板：**结论 → 证据链 → 解决机制 → 未确定项**；需要面向他人交付时，可切换为完整分析报告（见本节末尾）。

- **结论**：commit、所属版本、可信度（高/中/低）+ 依据
- **证据链**：版本锚点 → 定位依据（blame / pickaxe / -L 具体命中）→ 语义筛选 → 交叉验证 → 其它佐证
- **解决机制**：报错触发条件 → 变更内容 → 消除机制 → 反事实自检（只回退这一行，报错是否必然重现？）
- **未确定项**：多候选时列出全部候选、各自可信度，以及一条可执行的区分建议

**需要完整分析报告时**，可以要求技能输出深度模式（说「分析报告 / 详细报告 / 输出分析报告」，或在阶段 3 确认闸门勾选「顺便输出完整分析报告」）。报告面向未参与取证的人阅读（客户、开发人员、后续接手的支持工程师），适合直接作为问题分析报告交付，结构为五段：

1. **问题现象描述** —— 现场观察与触发条件、环境信息、关键证据（日志原文 / 量化数据）、初步排查与已排除项
2. **问题分析** —— 分层展开：现场日志分析 → 代码梳理 → 验证（本次取证执行的验证与现场调试证据分开写）→ 修复对照（高版本 / 社区 patch）
3. **分析结果** —— 每个子问题一句话根因（条件 → 行为 → 后果）
4. **解决方案** —— 分问题给出方案、影响范围、具体操作步骤、可信度与降级理由
5. **后续计划与建议** —— 预防性建议、现场观察到的其它风险、未确定项与补验路径

报告内容全部来自取证结果，并明确区分「本次取证执行的验证」与「用户提供的现场调试证据」，可信度与无法验证项照常标注。报告骨架由 `scripts/report.sh --report` 生成 —— 锚点卡、版本归属与 `VERIFY|` 行由脚本预填，模型只补叙述，避免誊写时放大可信度。

**完整分析报告示例**。先用 `report.sh --report` 生成骨架并预填取证资产，再补全叙述：

```bash
$S/report.sh <repo> --report \
  --issue-ref v1.2.0 --fixed-ref v1.3.0 --candidate <fix-commit> \
  --path src/parser.c --range 120,150 --error-file error.log \
  --verify-file verify.out
```

输出形态如下（示例中的项目、路径与数值均为占位符）：

````markdown
# <组件> 解析超长输入时崩溃分析报告

> 结论摘要：输入长度超过 <N> 字节时，<parse()> 对缓冲区长度判断缺失边界检查，导致越界写入；
> 修复提交 <fix-commit>（<fix-sha>），首次修复版本 <v1.3.0>；可信度：高
> （方法 B 通过 + 版本归属唯一 + 方法 C 反向验证通过）。

## 1. 问题现象描述

- **现场观察**：<环境> 下处理含 <N> 字节字段的输入时进程以信号 <SIG> 退出，短输入正常。
- **环境信息**：<OS> / <组件> <v1.2.0>；执行 `<version-cmd>` 得到上述版本信息。
- **关键证据**：日志原文 `<error-line>`；统计命令 `<count-cmd>` 在 <N> 份日志中命中 <N> 次。
- **初步排查**：已排除输入文件缺失、权限与配置差异；问题只在超过阈值的长输入上复现。

## 2. 问题分析

### 2.1 超长输入触发越界写入

#### a. 现场日志分析

统计结果显示崩溃前最后一次调用均停留在 <parse()>；日志原文：`<error-line>`。
调用栈指向 `src/parser.c:<line>`，与长度阈值行为一致。

#### b. 代码梳理

调用链为 `<entry>() → <parse>() → <copy>()`。在 <v1.2.0> 中，<parse()> 只检查
剩余长度 `> 0`，未保证目标缓冲区可容纳完整字段，随后 <copy>() 越界写入。

#### c. 验证

- **本次取证执行的验证**：`version_bisect.sh` 判定 `v1.2.0=VERIFIED_BAD`、
  `v1.3.0=VERIFIED_GOOD`，`ATTRIBUTION_STATUS=VERIFIED`；`verify.sh` 方法 B 通过，
  方法 C 反向验证通过（`VERIFY|<cand>|A=...|B=pass(...)|C=pass(...)`）。
- **现场调试证据**：用户未提供 gdb / core 调试记录；上述现场日志由用户提供，未重复执行。

#### d. 修复对照

<fix-commit> 在 <parse()> 中增加长度下界判断，并在 <copy>() 前拒绝超出目标缓冲区的
字段；diff 关键行：

```diff
- if (remaining > 0) {
+ if (remaining > 0 && remaining <= sizeof(dst)) {
```

修复后的处理路径在相同输入上返回错误码而不是继续拷贝，与现场崩溃条件对应。

## 3. 分析结果

- 子问题 1：输入长度超过缓冲区容量 → 长度检查缺失 → <copy>() 越界写入并触发崩溃。
- 子问题 2：错误路径未记录上下文 → <v1.3.0> 仅修复崩溃，日志仍缺少字段长度信息（待确认）。

## 4. 解决方案

### 问题 1：超长输入导致越界写入

- **方案**：升级至 <v1.3.0>，或向 <maintenance-branch> backport <fix-commit>。
- **影响范围**：所有调用 <parse()> 且允许外部输入超过 <N> 字节的路径。
- **具体操作**：备份并停止服务 → 安装 <v1.3.0> → 启动并执行 `<version-cmd>` 与长输入回归用例。
- **可信度**：高（方法 B 通过；版本归属唯一；方法 C 反向验证通过）。

## 5. 后续计划与建议

- 增加长度边界回归测试，覆盖 `<N>`、`<N-1>`、`<N+1>` 三组输入。
- 识别并记录超长字段来源，评估上游输入校验。
- 未确定项：现场日志只覆盖 <OS>/<architecture>，其它平台尚未验证。
````

未定位到修复时，第 4 节改为临时缓解方案与下一步建议，并在结论摘要中标注 `LATEST_STATUS=BAD` 与已排除范围；多发布线时按发布线分别列出升级版本与 backport 目标。

**可信度判定**（不是拍脑袋，有明确门槛）：

| 等级 | 条件 |
|---|---|
| **高** | 强候选唯一 + 方法 B 通过 + 下列任一：真实 bisect 通过 / 反向验证通过 / message 与 issue 明确对应 |
| **中** | 强候选唯一但只有静态证据；或多候选但其中一个在 3 条通道命中而其余只有 1 条 |
| **低** | 仅单通道命中、语义关联弱；或候选无法区分；或仓库历史不完整 |

降级理由必须写进「可信度」行，不允许只给等级。

---

## 脚本参考

skill 自带 8 个取证脚本，都可以直接单独调用。

| 脚本 | 用途 | 关键选项 |
|---|---|---|
| `acquire.sh` | 阶段 0：获取仓库 | `--dest` `--checkout` `--full` `--offline`（关闭 Git 网络协议与 fetch，非系统级隔离） |
| `anchor.sh` | 阶段 1：版本锚点 | `--path` `--limit`；修复版本传 `-` 进入降级模式 |
| `version_bisect.sh` | 阶段 1.5：**版本维度**判定 | `--path` `--range` `--range-path` `--contains` `--contains-path` `--sym` `--sym-path` `--missing` `--missing-path` `--run-cmd` `--timeout` `--all-versions` `--tag-list` `--error-file` |
| `extract_symbols.py` | 阶段 2：符号/关键词抽取 | `--kind syms\|greps\|paths` |
| `collect.sh` | 阶段 2：六通道取证 | `--path` `--range` `--sym` `--symfile` `--grepfile` `--fixed` `--wide` `--no-G` `--min-weight` |
| `inspect.sh` | 阶段 3：候选语义卡片 + 版本归属 | `--path` `--sym` `--fixed` `--error-file` `--context` |
| `verify.sh` | 阶段 4：三种验证方法 | `--A` `--B` `--path` `--sym` `--range` `--fixed` `--run-cmd` `--timeout` `--mainline` `--keep` `--no-run` |
| `report.sh` | 最新版仍未修复时：社区 issue 草稿 / 修改建议；`--report` 生成完整分析报告骨架（预填锚点卡 / 版本归属 / VERIFY 行） | 常规草稿由 `version_bisect.sh` 自动调用；`--report` 在阶段 6 写报告前调用 |

**判据三态约定**（`version_bisect.sh` 与 `verify.sh` 完全一致）：

| 退出码 | 判定 | 含义 |
|:---:|---|---|
| `0` | VERIFIED_BAD | 缺陷仍然存在 |
| `1` | VERIFIED_GOOD | 缺陷已经消失 |
| `125` | UNKNOWN | 显式跳过：该版本无法判断 |
| 其它 | UNKNOWN | 非预期退出码 —— **不能**当成已修复 |

> `make` 因缺编译器而返回 127 会被判成 UNKNOWN，而不是"这个版本修好了"。
> 宁可说"无法判断"，也不能给一个基于环境故障的假结论。
>
> ⚠ `--run-cmd` 会**执行用户提供的 shell 命令**（在临时 worktree 里）。
> 只对信任的仓库使用。

**判据超时（防卡死）**：判据命令可能永远不返回（等网络、等 stdin、跑不完的
测试、起了守护进程）。所以判据带截止时间（默认 300 秒，`--timeout` 覆盖），
超时会**杀掉整棵进程树**（只杀顶层会留下孤儿继续跑），该版本判 `UNKNOWN`。

> 超时归入 `UNKNOWN` 而不是 `GOOD` —— "我没能在合理时间内得到结论" ≠ "缺陷已消失"。
> 把它当成 `GOOD` 会输出一个基于超时假象的修复结论，比没有结论糟糕得多。
>
> 判据确实要跑很久时用 `--timeout 1800` 之类的更宽时限。
>
> 自动判据（只给 `--path`）只报告代码片段 `UNCHANGED` / `CHANGED`，不能证明缺陷是否修复：此时输出 `ATTRIBUTION_STATUS=HEURISTIC_ONLY` 与 `AUTO_TABLE`，**不会输出确定的 `FIX_VERSION`**。多路径请用 `--missing-path PATH=TEXT` 等绑定式参数；merge commit 反向验证默认 `--mainline 1`。

`collect.sh` 的输出是**加权证据表**，机器可读行格式：

```text
CAND|<short-sha>|<full-sha>|<权重>|<证据条数>|<日期>|<标题>|<所在分支>
```

单独用某个脚本：

```bash
# 在仓库目录下
S=./scripts

# 第一步：版本维度 —— 先确定 bug 在哪个版本消失
bash "$S/version_bisect.sh" <repo> v1.0.0 v2.0.0 \
  --path src/foo.c --contains 'strcpy(buf, s);'
# → FIX_VERSION=v1.1.0   STILL_BROKEN_BEFORE=v1.0.1

# 第二步：在收窄后的区间里做提交级取证
bash "$S/collect.sh" <repo> v1.0.1 v1.1.0 \
  --path src/foo.c --range 80,95 \
  --fixed /tmp/fixed.txt --error-file /tmp/error.log

# 第三步：拿真实 bisect 证据（判据：触发条件仍在 → exit 0）
bash "$S/verify.sh" <repo> <candidate> --A v1.0.1 --B v1.1.0 \
  --path src/foo.c --run-cmd 'make 2>&1 | grep -q "error: .FOO_H. undeclared"'
```

在 Windows PowerShell 里（假设 Git Bash 在 `C:\Program Files\Git`）：

```powershell
& 'C:\Program Files\Git\bin\bash.exe' 'C:\path\to\defect-resolution\scripts\collect.sh' `
    <repo> v1.0 v2.0 --path src/foo.c --range 80,95
```

---

## 证据模型

每条证据带权重，权重和决定候选排序。**权重高 ≠ 可信度高** —— 可信度还要看验证结果。

| 证据 | 权重 | 说明 |
|---|:---:|---|
| 修复代码行 pickaxe（限路径） | 5 | 最强信号：修复版原文出现在该提交里 |
| 报错符号 pickaxe（限路径） | 4 | `-S` 命中 |
| `-G` 正则命中（限路径） | 3 | 内容改写但出现次数不变（条件判断、边界计算） |
| `-L` 行范围变更历史 | 3 | 该行区间的完整演变 |
| blame 锚定区间归属 | 3 | 报错区在修复版本中的实际位置归属 |
| 报错行被删除/改写 | 3 | 内容在修复版本中消失 |
| 报错符号 pickaxe（全仓） | 3 | 修复可能在别处 |
| commit message 命中 issue 号 | 2 | `#1234` / `fixes #1234` / `Closes:` |
| 问题版本报错行的原始归属 | 2 | |
| 同目录兄弟文件 / 构建文件 / 符号全仓改动 | 1 | **弱信号，必须人工确认** |

---

## 什么时候该用 / 不该用

**该用：**

- 上游项目报了个错，想知道官方**在哪个版本**修好的
- 上游项目报了个错，想知道官方是**哪次提交**修的
- 需要确认某个 backport / cherry-pick 是否包含真正的修复
- 想定位「这个 bug 是哪次改动引入的」（反向归因，同一套证据链）
- 排查 CI 偶发失败：是哪个提交开始出现的（真 bisect）
- **私有项目 / 本地代码**的同类问题（只要是 git 仓库，流程一致，全程本地）
- 给团队解释「这个报错到底为什么消失了」

**不该用：**

- 要**写**一个新修复（这是改代码任务，不是取证任务）
- 只问某行代码是谁写的（`git blame` 一句话的事）
- 修复 commit 已经知道了，只需要解释代码
- 代码评审、常规 git 操作

---

## 不知道修复版本？最新版还没修好？

用户常常**只知道坏版本**（"v1.0.0 上有这个错"），不知道后来有没有修。
这时把修复版本省略或写成 `-`，脚本按**仓库最新代码**处理：

```bash
bash "$S/version_bisect.sh" <repo> v1.0.0 --path src/foo.c --contains 'strcpy(buf, s);'
# 或显式写成 -
bash "$S/version_bisect.sh" <repo> v1.0.0 - --path src/foo.c --contains 'strcpy(buf, s);'
```

脚本会**额外**对最新代码单独判一次（最新代码上可能没有 tag，只看版本序列
推不出最新版的状态），输出 `LATEST_STATUS=BAD|GOOD|UNKNOWN` 与 `LATEST_COMMIT`。

**若最新代码上问题仍然存在**，自动生成下一步（`scripts/report.sh`）：

| 仓库 | 输出 |
|---|---|
| **开源项目** | 可直接粘贴的**社区 issue 草稿**：问题描述、影响版本、复现步骤（就是判据命令）、期望行为；附提 issue 入口，并提醒**先搜重**避免重复提单 |
| **私有 / 本地项目** | **修改建议草稿**：可疑代码位置、需要核对的点、修复方向、必须补的回归测试、开发人员的核对清单 |

> ⚠ **只生成草稿，不发送任何东西。** 没有网络调用、不读凭据、不打开浏览器。
> issue 要你确认后自己粘贴出去；修改建议交给开发人员评估。
> 修复建议**不是已经验证过的补丁** —— 没构建过、没跑过测试。

机器可读出口：`REPORT_KIND=upstream-issue|fix-suggestion`、`REPORT_DRAFT_ONLY=yes`、`ISSUE_URL=...`。

---

## 已知局限

诚实地说明边界，比假装什么都能干有用：

- **浅克隆会让结论失真。** blame / pickaxe / merge-base 全部依赖完整历史。skill 会强制 blobless clone 并做体检，但如果你自己喂了一个 `--depth=1` 的仓库，可信度要下调。
- **上游 rebase / squash 会抹掉原始提交。** 修复被压扁后原始 commit 不存在了，此时只能给出"包含该修复的首个发布 tag"，并在可信度里说明。
- **没有复现命令就没有真实 bisect。** 静态证据只能排除"更早的等价修复"，不能证明原报错真的消失 —— 结论里会如实标注，可信度封顶「中」。
- **修复不在报错文件里时信号很弱。** 改 Makefile、头文件、依赖 pin、CI 配置的场景，通道 6 只能给出权重 1 的弱线索，需要人工确认。
- **UNKNOWN 不会被当作已修复。** 判据命令返回非预期退出码或超时，版本状态为 UNKNOWN；`BAD → UNKNOWN → GOOD` 只给出可能的修复区间，不输出确定的 `FIX_VERSION`。
- **版本判定依赖发布标签。** 项目不打 tag、用 release 分支发版、或"版本"对应 tarball 而非 git tag 时，无法给出发布版本号 —— 此时只给 commit 与分支，并如实说明。
- **同一 bug 可能有多个修复。** 主干和 `X.Y-stable` 各自修一次（backport）时，skill 会给出两个候选并标明各自适用的分支与版本。
- **只覆盖 Git。** Mercurial / SVN 的历史无法直接分析。
- **不联网查 issue 内容。** issue 号只用于在 commit message 里做本地匹配；要看 issue 正文请自行打开链接。

---

## 参与贡献

发现 bug、想加一条取证通道、或者想改进判据设计，都欢迎。

```bash
git clone https://github.com/yanyan2015/defect-resolution.git
cd defect-resolution
bash test/run-tests.sh        # 跑取证脚本的回归测试
```

提交 PR 前请读 [CONTRIBUTING.md](CONTRIBUTING.md)。安全相关问题请按 [SECURITY.md](SECURITY.md) 私下报告，不要开公开 issue。

设计取舍与取舍理由见 [DESIGN.md](DESIGN.md)。

---

## License

[MIT](LICENSE) © 2026 yanshuai

脚本与文档均以 MIT 协议发布。你可以在自己的项目里自由使用、修改、分发。
