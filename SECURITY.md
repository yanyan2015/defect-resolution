# Security Policy

## Supported Versions

| Version | Supported |
|---------|:---------:|
| latest  | ✅        |

本项目处于早期阶段，仅维护最新版本。

## Reporting a Vulnerability

如果发现安全问题，请**不要**开公开 issue。

1. **不要**公开披露，也不要在公开 issue / PR / discussion 里提及细节。
2. 使用 [GitHub Security Advisory](https://github.com/yanyan2015/defect-resolution/security/advisories/new) 私下报告。
3. 请包含：
   - 复现步骤
   - 受影响文件与行号
   - 潜在影响范围
   - 你建议的修复方式（如有）

我们会在 **5 个工作日**内确认收到，并与你协同修复。

## Scope

本政策适用于 [yanyan2015/defect-resolution](https://github.com/yanyan2015/defect-resolution) 仓库。

## 威胁模型

这个 skill 会**执行 git 命令**，其中一部分会改动状态。理解信任边界是判断报告价值的前提。

### 信任边界

| 输入 | 信任级别 | 处理方式 |
|---|---|---|
| 仓库内容（文件、commit message、blob） | **不可信** | 只作为数据处理；绝不 `eval`，绝不当作命令执行 |
| `--run-cmd` 判据命令 | **用户授权** | 用户显式提供，等同于用户自己敲了这条命令 |
| 报错文本 | **不可信** | 抽取符号时过滤；绝不直接拼进 shell 命令 |
| 仓库地址 | **半可信** | 仅用于 `git clone`；不拼接进其他命令 |

### 具体防护措施

1. **不执行仓库内容。** 从报错信息中抽取的符号只用于 `git log -S` 的**参数**（单引号包裹），永远不会被作为命令执行。仓库里的任何文件、脚本、Makefile target 都不会被 skill 自动运行。
2. **写操作隔离。** 所有会改动工作树的操作（`bisect` / `revert` / `checkout`）都在**临时 `git worktree`** 中进行，用户的工作区与索引完全不受影响。
3. **临时目录清理。** 脚本通过 `trap` 保证异常退出、Ctrl+C(SIGINT)、SIGTERM 时也会清理临时目录与临时 worktree。`verify.sh --keep` 是**唯一**的例外 —— 它显式保留 worktree 供排查，并在输出里给出完整的路径与可复制的清理命令。
4. **不修改用户配置。** 不改动 `~/.gitconfig`，不改全局 git 设置，不碰用户的分支、标签或远程配置。
5. **网络边界。** 只在 `git clone` 以及 blobless clone 首次按需取 blob 时联网。**不会**向任何第三方服务发送报错内容、代码片段或仓库内容。
6. **参数注入防护。** 所有来自用户输入的参数（符号、路径、判据命令）都经过引用处理；`git log -S` / `-G` 的参数一律用单引号包裹，避免 shell 展开。

### 报告生成（`report.sh`）的安全边界

当判定**最新代码上问题仍然存在**时，`report.sh` 会生成一份草稿：

- 开源项目 → 社区 issue 草稿（含提 issue 入口）
- 私有项目 → 修改建议草稿

它**只做字符串拼接与文件读取**：

- ❌ **不发送任何东西。** 没有 HTTP 请求、不调 API、不打开浏览器、不发邮件。
- ❌ 不读凭据、不读 `~/.ssh` / `~/.aws`、不读取 `remote` 的认证信息。
- ❌ 不修改仓库、不创建分支、不写 issue。
- ✅ 只读 `git remote get-url origin`（用于给出提 issue 入口），
  读用户显式传入的 `--error-file`。
- 生成的内容是**草稿**，必须由人确认后自己粘贴出去。
  修复建议明确标注"**不是已经验证过的补丁**"—— 没构建过、没跑过测试。

机器可读出口里也有 `REPORT_DRAFT_ONLY=yes`，方便上层 agent 判断
"这只是草稿，不能直接发出去"。

### 判据的三态约定：为什么"非 0"不等于"修好了"

`--run-cmd` 的退出码被解释成**三态**，而不是简单的"非 0 = 好"：

| 退出码 | 判定 | 含义 |
|:---:|---|---|
| `0` | BAD | 缺陷仍然存在 |
| `1` | GOOD | 缺陷已经消失 |
| `125` | UNKNOWN | 显式跳过：该版本无法判断 |
| 其它 | UNKNOWN | 非预期退出码 |

这条约定是**安全边界的一部分**：一条 `make test` 因缺编译器而返回 127，
如果被当成 GOOD，工具就会如实报告"这个 bug 在 v1.2.0 修好了" ——
一个基于**环境故障**的、看起来确定的错误结论。判成 UNKNOWN 意味着
"我没能验证"，而不是"验证失败了"或"验证通过了"。

`version_bisect.sh` 与 `verify.sh` 使用**完全一致**的约定，
`references/verification.md` 有完整说明。

### 判据超时：不会挂死

`--run-cmd` 的判据可能永远不返回（等网络、等 stdin、跑不完的测试、
起了守护进程）。所以判据**带截止时间**（默认 300 秒，`--timeout` 覆盖），
超时会**杀掉整棵进程树** —— 只杀顶层进程会留下孤儿继续跑
（`make → cc → ld` 这种嵌套很常见）。

超时归入 **UNKNOWN**，与"编译器没装""依赖缺失"同一类：都意味着
"我没能在合理时间内得到结论"，**绝不能**当成 GOOD。

> 超时当成 GOOD 会输出一个**基于超时假象**的修复结论 ——
> 一个看起来确定、实际上毫无依据的错误结论。归因错误比归因失败更糟。

`verify.sh` 方法 A 在**所有提交都被跳过**时判 `inconclusive`，
不报"通过" —— git 在这种情况下输出 `The first 'bad' commit could be
any of:`，那句话里同样含有 `first 'bad' commit` 字样，极易被误读。

### 私有仓库的额外边界

非开源 ≠ 非 git。大多数私有项目用 git，只是不公开。这类场景多一条泄露通道：**fetch 本身就会泄露信息** —— 向远端请求一个 ref，等于告诉远端"有人在查这个分支"。

因此：

- **本地私有仓库默认零网络。** 取证流程不需要 fetch，所有脚本都在本地仓库里操作。
- **`acquire.sh --offline` 可强制零网络**：禁用 `GIT_TERMINAL_PROMPT`（不弹认证框）、禁用代理变量、跳过 fetch、强制使用完整 clone（因为 blobless 的按需取 blob 需要联网）。
- **私有仓库的远程 URL 需要 clone 才能取证**，这必然走网络。正确做法是先向用户确认，而不是默默 clone。若你已经在处理敏感仓库，请优先提供本地路径。
- skill **不会**读取与取证无关的文件（如 `~/.ssh`、`~/.aws` 等凭据目录）。

```bash
# 私有仓库：强制零网络
bash acquire.sh /path/to/private-repo <ref> --offline
```

### 明确的越界（不会做的事）

为了避免误解，这里明确列出本 skill **不会**执行的操作：

- ❌ 不会执行用户仓库里的任何脚本、测试或 `make` target（除非用户通过 `--run-cmd` 显式指定）。
- ❌ 不会把报错内容、代码片段、仓库内容或 commit message 发送到任何外部服务（包括搜索引擎、LLM API、遥测）。
- ❌ 不会修改、删除或重置用户的分支、标签、stash 或远程配置。
- ❌ 不会在你的仓库里创建分支 —— 所有临时状态都在独立的临时 worktree 中。
- ❌ 不会读取与取证无关的文件（如 `~/.ssh`、`~/.aws` 等凭据目录）。

## 风险提示：使用 `--run-cmd` 时

`--run-cmd` 是本 skill 唯一会执行**你提供的命令**的地方，也是唯一需要你自行承担判断的地方：

- 判据命令会在**临时 worktree** 中执行，工作目录是那个临时目录。
- 它**继承你的 shell 环境**（包括 `PATH`、代理设置、环境变量）。请不要把含凭据的变量当作必要输入。
- 它**可能有网络访问能力**（比如 `make` 触发依赖下载）。如果你在处理不可信仓库，请确认这条命令不会做你不希望它做的事。
- 建议判据尽量简单、可离线、只读。例如：

  ```bash
  # ✅ 好的判据：只读、离线、明确
  --run-cmd 'make foo.o 2>&1 | grep -q "error: .FOO_H. undeclared"'

  # ⚠️ 需要警惕：会执行仓库里的构建脚本
  --run-cmd './run_all_tests.sh'
  ```

- **判据命令的错误退出码会被当成 UNKNOWN（跳过），不会污染结论** ——
  但它会让方法 A 变成 `inconclusive`，可信度无法升高。命令写不对时，
  结论里必须写明"验证未做成"，不能默认当成"验证通过"。

### npm 安装器（`npx @yanyan2015/defect-resolution install`）的行为

`bin/cli.js` 在任何平台上都会：

- **写** 目标 skill 目录（`~/.claude/skills/defect-resolution`）—— 只做文件复制。
- **写** 该目录下的 `.install-info.json` 安装标记。
- **写** 各 harness 的**指令文件**（见下表），且只追加一段带标记的内容。
- **读** `git --version` / `bash --version` 做运行时依赖检查 —— 只读，失败仅提示不阻断。

#### 多 harness 支持：写到哪些文件

本工具是 **skill**（markdown + 脚本），不是 MCP server —— 所以落点是
**文件**，不写 `mcpServers` 进程配置。

| Harness | 写入的文件 |
|---|---|
| Claude Code | `~/.claude/skills/defect-resolution/` + `~/.claude/CLAUDE.md` |
| Codex CLI | `~/.codex/AGENTS.md` |
| Gemini CLI | `~/.gemini/GEMINI.md` |
| Qwen Code | `~/.qwen/QWEN.md` |
| Kimi Code | `~/.kimi-code/AGENTS.md` |
| DeepSeek Harness | `~/.dsh/AGENTS.md` |
| opencode | `~/.opencode/AGENTS.md` |
| Hermes Agent | `~/.hermes/AGENTS.md` |
| GitHub Copilot | 当前项目的 `.github/copilot-instructions.md`（**没有全局位置**，且只在显式 `--target=copilot` 时写） |

指令文件里的内容用 `<!-- defect-resolution:begin/end -->` 包起来：

- **重复安装不会重复追加** —— 先删掉旧的标记段再写新的。
- **只动标记段**，你在同一文件里写的其它内容原样保留。
- **卸载只移除这一段**，不删除你的文件。
- 默认只写**已检测到**的 harness（按目录是否存在判断，不执行任何程序）；
  `--target=all` 才写全部。
- 不读、不改 harness 的其它配置（`settings.json`、`config.toml`、`mcp.json` 一概不碰）。

卸载时（`defect-resolution uninstall`）：

- **只删** 有有效 `.install-info.json` 标记的目录。标记缺失、损坏，或其中的
  `targetDir` 与实际目录不符时，**拒绝递归删除**并提示你手动处理 ——
  不会因为"目录里有个 SKILL.md"就把整个目录删掉。

它**不会**：联网（`npm install` 本身除外）、修改 PATH 或任何环境变量、执行 skill 的取证脚本、读取或改动目标目录之外的任何文件。

### Windows 安装器的行为

`install.ps1` 在 Windows 上会：

- **读** Git for Windows 的安装位置（PATH、常见安装路径、注册表）—— 只读。
- **写** 目标 skill 目录（默认 `%USERPROFILE%\.claude\skills\defect-resolution`）。
- **写** 用户级 `PATH` 环境变量 —— 只添加 Git Bash 目录，且在 `.install-info.json` 里记录「是否由本脚本添加」。卸载时**只移除自己添加的那条**，不会误删你原有的 PATH 配置。
- **执行** 临时 smoke 测试脚本（在系统临时目录创建、用完即删）。

#### 目标目录的安全校验

`-Target` 是用户可控的，而卸载会对它执行递归删除。所以安装与卸载**都**会先做
路径校验（`Normalize-InstallTarget` + `Test-SafeInstallTarget`）：

| 目标 | 结果 |
|---|---|
| 磁盘根目录（`C:\`、`\\server\share\`） | ❌ 拒绝 |
| 用户主目录本身 | ❌ 拒绝 |
| Windows 系统目录 / `Program Files` / `ProgramData` | ❌ 拒绝 |
| 源码仓库**本身** | ❌ 拒绝（会覆盖/删除你的源码） |
| 源码仓库的**父目录** | ❌ 拒绝（卸载会连带删掉源码仓库） |
| 源码仓库**内部**的目录 | ❌ 拒绝 |
| 通过符号链接 / Junction 绕过的上述路径 | ❌ 拒绝（会解析到真实路径再判断） |

拒绝是**硬失败**（退出码非 0，不做任何改动），不是"警告后继续"。

卸载还有第二道防线：目标目录里必须存在**有效的** `.install-info.json`
（能解析，且 `targetDir` 与该目录一致），否则**不删**，只提示。
元数据损坏时安全降级 —— 保留目录，并告知用户。

> `-Force` **不能**绕过磁盘根目录与系统关键目录的保护。
> 它只表示"确认覆盖已存在的安装目录"。

#### PATH 的生命周期

- 安装时若 PATH 里**本来就有** Git Bash 目录，则**不添加**，`addedToPath=false`。
- 卸载时依据**安装元信息里的原始** `bashBinDir` 清理 —— 即使用户之后升级或
  移动了 Git for Windows，也能正确移除当初加的那一条。
- 元数据缺失或损坏时**不猜测**、不改动 PATH，并明确告知用户。
- `-Scope AllUsers` 装到 ProgramData，但**不修改**任何 PATH —— 机器级 PATH
  需要管理员权限且影响所有用户，脚本不自动代劳，而是给出操作指引。

它**不会**：

- 修改 `HKLM` 或其它需要管理员权限的注册表项。
- 修改系统级 PATH（`AllUsers` 作用域也不改用户级 PATH —— 那不是"所有用户"的配置）。
- 执行仓库里的任何脚本（除了本仓库自带的 `scripts/*.sh`，用于自检）。
- 访问网络。

**执行策略**：Windows 默认禁止运行未签名脚本。若报"禁止运行脚本"，执行：

```powershell
Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned
```

这条命令只影响当前用户，是安全的常用设置。

## Non-security Bugs

普通 bug、功能请求、使用问题请直接开 issue —— 不需要走私下披露流程。

## Disclosure

- 在我们发布修复之前，请不要公开披露问题细节。
- 我们会在 release notes 中致谢报告者（除非你希望匿名）。
