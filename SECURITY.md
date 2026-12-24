# Security Policy

## Supported Versions

| Version | Supported |
|---------|:---------:|
| latest  | ✅        |

## Reporting a Vulnerability

发现安全问题请不要开公开 issue，使用 [GitHub Security Advisory](https://github.com/yanyan2015/defect-resolution/security/advisories/new) 私下报告，附复现步骤、受影响文件、影响范围与建议修复方式。我们会在 5 个工作日内确认收到。

## Scope

本政策适用于 [yanyan2015/defect-resolution](https://github.com/yanyan2015/defect-resolution) 仓库中的脚本、安装器与文档。

## 信任边界

| 输入 | 信任级别 | 处理方式 |
|---|---|---|
| 仓库文件、commit message、blob | 不可信 | 作为数据处理，不作为 shell 命令执行 |
| 报错文本与抽取出的符号 | 不可信 | 作为 `git log -S/-G/--grep` 的参数传入，不拼入 `eval` |
| 仓库 URL 与 ref | 半可信 | 校验协议与开头字符后传给 `git clone/fetch` |
| `--run-cmd` 判据命令 | 用户授权 | 等同于用户自己执行该 shell 命令 |

## 脚本的安全行为

- **不执行仓库内容。** 除用户显式提供 `--run-cmd` 外，脚本不会运行仓库中的脚本、Makefile target 或测试。
- **参数不以选项形式注入。** 以 `-` 开头的 ref 被拒绝；Git 参数通过数组或位置参数传递；符号与路径用 `--` 分隔。
- **写操作隔离。** `verify.sh`、`version_bisect.sh` 需要 checkout、bisect、revert 时在独立临时 `git worktree` 中操作，不修改用户工作区、索引、分支或 tag。Git 会在主仓库的 `.git/worktrees` 写入 worktree 元数据，清理时移除。
- **临时资源清理。** 正常退出、异常退出、SIGINT/SIGTERM 通过 trap 清理临时目录、worktree 与正在运行的判据进程组。`verify.sh --keep` 显式保留 worktree 供排查，并打印清理命令。
- **不改用户配置。** 不修改 `~/.gitconfig`、全局 Git 设置、远程配置或凭据文件。
- **网络边界。** 只有 `acquire.sh` 的远程 clone/fetch，以及 blobless clone 首次按需取 blob 需要网络；脚本不向第三方服务发送报错内容、代码或 commit message。

## `--run-cmd` 的边界

`--run-cmd` 是本工具唯一执行用户命令的入口：

- 命令在临时 worktree 中运行，继承当前用户权限、环境变量、代理与网络能力。
- 命令可能构建仓库代码或运行测试脚本，能做什么取决于命令本身和被测仓库。
- 临时 worktree 不是安全沙箱，不能隔离文件系统、网络或进程。
- 只对信任的仓库使用；优先使用只读、离线、范围明确的判据命令。

退出码采用三态：`0` 表示缺陷仍存在（VERIFIED_BAD），`1` 表示缺陷已消失（VERIFIED_GOOD），`125` 或其它退出码表示 UNKNOWN。构建工具因环境问题返回非 0 时不会被当成修复。超时同样归入 UNKNOWN，并终止整个进程组。

## 私有仓库与 `--offline`

`acquire.sh --offline` 设置 `GIT_TERMINAL_PROMPT=0`、`GIT_ASKPASS=true`、`GIT_ALLOW_PROTOCOL=none`，清空代理变量，跳过 fetch，并强制完整 clone（blobless 首次取 blob 需要网络）。它关闭的是 Git 自身的网络协议与代理访问并跳过 fetch；**不是操作系统级网络隔离**，不能限制进程直接建连接，也不能阻止用户通过 `--run-cmd` 执行的命令继承环境、代理和网络能力访问网络。

对私有仓库，优先使用本地路径。远程 clone 与 fetch 会访问远端并暴露查询意图，应先取得用户授权。工具不读取 `~/.ssh`、`~/.aws` 等与取证无关的凭据目录。

## `report.sh` 的安全边界

最新代码仍存在缺陷时，`report.sh` 生成社区 issue 草稿或修改建议草稿：

- 只读取 Git 仓库信息与用户显式传入的 `--error-file`，不读取凭据。
- 不发起 HTTP 请求，不调用 API，不打开浏览器，不修改仓库。
- 输出是草稿，包含 `REPORT_DRAFT_ONLY=yes`，需要用户确认后自行粘贴；修改建议不是已验证的补丁。

## 安装器

### npm CLI（`bin/cli.js`）

- 复制 skill 文件到 `~/.claude/skills/defect-resolution`，写入 `.install-info.json` 安装标记，并按 harness 在用户级指令文件中追加 `<!-- defect-resolution:begin/end -->` 标记段。
- 只修改标记段，保留用户在同一个指令文件里的其它内容；重复安装不重复追加。
- 卸载只删除带有有效 `.install-info.json` 且 `targetDir` 匹配的目录；标记缺失或损坏时拒绝递归删除。
- 只读取 `git --version` 与 `bash --version` 做依赖提示，不联网、不修改 PATH、不执行 skill 的取证脚本。
- GitHub Copilot 的指引写到当前目录的 `.github/copilot-instructions.md`，只在显式 `--target=copilot` 时写入。

### Windows 安装器（`install.ps1`）

- 读取 Git for Windows 位置（PATH、常见路径、注册表）；复制 skill 文件到目标目录；默认把 Git Bash 目录加入用户 PATH 并记录是否由本脚本添加。
- 安装与卸载前校验目标路径，拒绝磁盘根目录、用户主目录、系统目录、Program Files、ProgramData、源码仓库本身及其父目录或子目录，并解析符号链接与 Junction。
- 卸载要求目标目录存在有效 `.install-info.json` 且 `targetDir` 匹配；只移除自己添加的 PATH 项。
- `-Scope AllUsers` 不自动修改 PATH，只给出手工配置说明。
- 安装器不访问网络。它会在临时目录执行本仓库自带的脚本做冒烟检查，不执行外部仓库内容。
- `-Force` 不能绕过系统关键目录保护。

Windows 默认禁止运行未签名脚本；可按需执行：

```powershell
Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned
```

## Non-security Bugs

普通 bug、功能请求与使用问题请直接开 issue。

## Disclosure

修复发布前请勿公开披露问题细节；release notes 中会致谢报告者（除非要求匿名）。
