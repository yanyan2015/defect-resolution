# 验证方法与判据

四种方法证明不同命题，互补使用：

| 方法 | 证明什么 | 不证明什么 |
|---|---|---|
| A 真实 bisect | 该 commit 是首个使报错消失的提交 | 为什么消失 |
| B 父提交对比 | 触发条件在该 commit 处被改变 | 改动就是用户报的那个修复（仍需语义核对） |
| C 反向验证 | 移除该 commit 后报错形态重现 | 若 revert 不干净则只能作为推演 |
| D 版本归属 | 哪个发布版本首次包含该修复 | 该版本用户是否实际不再报错 |

高可信度的典型组合：B 建立机制 + D 定位版本 + A 或 C 坐实唯一性。

## 判据三态约定

`verify.sh --run-cmd` 与 `version_bisect.sh --run-cmd` 使用相同约定：

| 退出码 | 状态 | 含义 |
|---|---|---|
| 0 | VERIFIED_BAD | 缺陷仍然存在 |
| 1 | VERIFIED_GOOD | 缺陷已经消失 |
| 125 | UNKNOWN | 显式跳过，该版本无法判断 |
| 其它非 0 | UNKNOWN | 非预期退出码，不能当成 GOOD |

`make test` 因缺编译器、依赖缺失或环境异常返回非 0 时，结论必须是 UNKNOWN。只有明确的 1 才算修复。

`--run-cmd` 执行用户提供的 shell 命令，在临时 worktree 中运行，继承当前环境变量、PATH、代理与网络能力，也能读写该用户可访问的路径。它等同于用户自己执行这条命令，只应对信任的仓库使用。临时 worktree 不是安全沙箱。

## 超时

判据命令可能等待网络或 stdin、运行不结束的测试、启动后台进程。`--timeout <秒>`（默认 300，或用环境变量 `DR_CRITERION_TIMEOUT`）设置截止时间；超时后向整个进程组发送 TERM 再发送 KILL，防止子进程树成为孤儿。

截止时间按实际经过时间计算，不按固定轮询次数计算：即使平台不支持小数 `sleep`、退化为每秒轮询，`--timeout 60` 仍在约 60 秒量级触发，而不是变成 300 秒。进程组无法终止时降级为终止组长并输出诊断；正常完成的命令不会被补发信号。

超时结果记为 UNKNOWN。`verify.sh` 方法 A 在所有提交都被跳过时判为 `inconclusive`，因为 git 的 `The first 'bad' commit could be any of:` 同样包含 `first 'bad' commit` 字样，不能据此宣称通过。

## 判据设计

报错是编译期：

```bash
--run-cmd 'make foo.o 2>&1 | grep -q "error: .FOO_H. undeclared"'
```

报错是运行期：

```bash
--run-cmd './prog 2>&1 | grep -q "segmentation fault"'
--run-cmd './test_foo; test $? -eq 139 && exit 0 || exit 1'
```

报错是静态属性：

```bash
--run-cmd 'grep -q "strcpy(dst, src)" src/foo.c'
--run-cmd '! grep -q "define FOO_H" include/foo.h'
```

静态判据验证的是“触发条件仍存在”，不是“报错确实消失”。修复 diff 极小且报错与该内容绑定紧密时可接受，结论中注明这一近似。

## 方法 A：真实 bisect

`verify.sh` 在临时 worktree 中执行 `git bisect start <B> <A>`，使“缺陷已消失”的 B 成为 git 的 bad 端，“缺陷仍在”的 A 成为 good 端，再运行判据脚本。UNKNOWN 被翻译为 git 的跳过（125）。

工程细节：

- 中间产物不得跨提交污染，判据中先清理或使用独立构建目录。
- 单步过慢时先尝试静态判据，或限定 bisect 路径。
- flaky 判据会打乱二分，必要时重复取多数，或放弃方法 A 改用 B + C。
- `git bisect log` 可存档作为证据。

未提供 `--run-cmd` 时只做静态扫描（候选之前、之后同路径的改动），静态扫描只能排除更早的等价修复，不能证明报错确实消失。

## 方法 B：父提交对比

```bash
git -C <repo> show <cand>^:<file>
git -C <repo> show <cand>:<file>
```

要同时成立：父提交中触发条件存在；候选提交中该条件被消除；diff 中的符号或文本与报错词汇对应。第三条不成立时降为弱通过。`--range` 对比父提交与候选提交中报错行的内容，内容未变时不应给强结论。

merge 提交用 `show -m --first-parent` 展开；若修复在第二父侧分支，真正的修复 commit 在分支历史里，可用 `git log -S <sym> <merge>^1..<merge>^2` 查找。

## 方法 C：反向验证

在修复版本的临时 worktree 中执行反向验证，检查 revert 是否干净，以及触发条件是否重建。判据命令沿用三态：退出 0 表示触发条件重建；退出 1 表示未重建；125 或其它退出码表示无法判断。

- 普通提交：`git revert --no-commit <cand>`。
- merge 提交：使用 `git revert -m <mainline> --no-commit <cand>`。默认 mainline=1（first-parent），与方法 B 的 `git show -m --first-parent` 一致；可用 `verify.sh --mainline N` 显式指定其它父提交。指定越界或无法确定主线时输出 `inconclusive`，不报告验证通过。
- revert 不干净（冲突）不能解释为“候选不是修复”，输出 `inconclusive`，结论以 B 为主并注明。
- revert 在临时 worktree 中进行，用户工作区、索引、未跟踪文件与已有 worktree 不受影响；异常退出与信号中断由同一 trap 清理临时资源。
- 候选混有无关改动时，结论注明反向验证针对整个 commit。
- 候选早于问题版本时，改为在问题版本上 `git cherry-pick -n <cand>` 观察报错是否消失。

## 方法 D：版本归属

详见 `version-attribution.md`。要点：不用 `git describe`；按 first-parent 拓扑分发布线；线内不用时间戳定序；多发布线分别给出结果并标记歧义；补充 `git branch -a --contains <fix>` 判断是否只在维护分支。

## `--keep`

`verify.sh --keep` 保留方法 A 与方法 C 的临时 worktree，并输出路径与清理命令。不加 `--keep` 时，正常退出、异常退出与信号中断都会清理 worktree 和判据进程组。

## 验证结果与可信度

| B | D 版本归属 | A 真实 | C | 可信度 |
|---|---|---|---|---|
| 通过 | 通过 | first bad = 候选 | — | 高 |
| 通过 | 通过 | — | 形态重建 | 高 |
| 通过 | 通过 | 静态扫描无更早等价修复 | — | 中～高（注明未运行） |
| 通过 | 无法给出发布版本 | — | — | 中（注明无 tag） |
| 通过 | — | — | — | 中 |
| 弱通过 | — | — | — | 中（注明机制关联不闭合） |
| 不通过或无法验证 | 任意 | 任意 | 任意 | 低，或回到阶段 2 |

UNKNOWN 表示验证未做成，不是验证通过；必须在未确定项中写明原因与补验路径。
