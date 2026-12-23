# 仓库获取与版本解析

## 来源判定

| 输入 | 处理 |
|---|---|
| 本地目录（含 `.git`） | 直接使用；`acquire.sh <dir>` 输出 `REPO=` 与 `SOURCE=local` |
| 本地目录（非 Git） | 无法做版本归因；给出明确诊断与出路，不用 `git init` 伪造历史 |
| 远程 URL | 先确认用户授权与凭据边界，再 `acquire.sh <url> [ref] --dest DIR` |
| 只给仓库名 | 确认平台后构造 URL；`gh repo view <name> --json url` 可辅助 |
| patch / 邮件列表 | `git apply --check` 定位目标版本；patch 内容通常对应修复 commit |

`acquire.sh` 接受的远程形式为 `https://`、`http://`、`ssh://`、`git://`、`git+https://`、`git+ssh://`、`file://` 与 `git@host:path`，拒绝以 `-` 开头的值。

## 私有仓库与离线模式

取证脚本只在本地执行 Git 命令，不把代码、报错或 commit message 发送到外部服务。需要额外边界时使用：

```bash
bash acquire.sh <本地仓库> <ref> --offline
```

`--offline` 设置 `GIT_TERMINAL_PROMPT=0`、`GIT_ASKPASS=true`、`GIT_ALLOW_PROTOCOL=none`，清空代理环境变量，跳过 fetch，并改用完整 clone。它约束的是 Git 通过自身协议发起的网络访问，不是操作系统级网络隔离；本地仓库本身不触发网络请求。

远程私有仓库必须 clone 才能取证，这会访问网络。先向用户确认；敏感环境优先提供本地路径。即使 fetch 一个 ref 也会向远端暴露查询意图。

## clone 策略

默认：

```bash
git clone --filter=blob:none --no-checkout -- <url> <dest>
```

保留完整提交与 tree，按需获取 blob。禁止 `--depth=1` 或 `--shallow-since`。需要离线反复验证或仓库较小时使用 `--full`。大仓库尽量限定路径，减少按需 blob 下载。

## 完整性体检

```bash
git -C $REPO rev-parse --is-shallow-repository
git -C $REPO rev-list --count HEAD
git -C $REPO log -1 --format='%H %cd' --date=iso
```

浅克隆需 `git fetch --unshallow`（需要网络与授权），否则结论可信度受限。远程仓库缺少目标 ref 时，`acquire.sh` 会尝试 fetch；离线模式只使用本地已有 ref。

## ref 解析

1. `git rev-parse --verify '<ref>^{commit}'`：覆盖 tag（含 annotated）、分支、commit 与 `HEAD~N`；以 `-` 开头的值直接拒绝。
2. 失败时在联网授权下 fetch tag 或分支后重试。
3. 仍失败时列出相近候选 `git tag -l '*<fragment>*'`、`git branch -a | grep <fragment>`。
4. 版本号与仓库 tag 风格不一致时先 `git tag -l | grep <version>`。

## 输入缺失时的降级

- 只有已修复代码文本：用特征行运行 `collect.sh --fixed`。
- 只有修复版本：问题版本取 `<fix>^` 或最近 tag。
- 只有问题版本：修复版本按 HEAD 处理，运行 `version_bisect.sh <repo> <bad> -`。
- 仓库无 tag：用 commit / 分支作为版本锚点，结论中说明无法给出发布版本号。

## 清理

`acquire.sh` 输出的 `CLEANUP=rm -rf <dir>` 在用户确认结论后执行。`verify.sh` 与 `version_bisect.sh` 的临时 worktree 在正常与异常退出时自动清理；`verify.sh --keep` 是显式保留的例外，会打印清理命令。
