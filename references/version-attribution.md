# 版本归属与发布线

回答“这个 bug 在哪个版本修好的”需要区分：

| 概念 | 定义 | 用途 |
|---|---|---|
| 最近上游 tag | `git describe --tags --abbrev=0 <commit>` | 仅用于定位，不能当作修复版本 |
| 首次包含修复的发布版本 | 同一发布线上最早包含修复 commit 的 tag | 修复版本 |
| 上一个仍含缺陷的版本 | 同一发布线上紧邻修复版本之前的 tag | 升级建议的起点 |

`git describe` 返回最近的可达祖先 tag；修复落在两个 tag 之间时，它给出的是上一个仍带缺陷的版本。

## 数据结构与统一算法

实现位于 `scripts/lib.sh`，`anchor.sh`、`version_bisect.sh`、`inspect.sh`、`verify.sh`、`report.sh` 复用同一套函数。

1. **tag 解引用到 commit**：`list_release_tags` 读取 `refs/tags`，annotated tag 取 `^{commit}` 对应的 commit；指向 blob/tree 的 tag 不是发布版本，忽略。每个 tag 的 commit 必须确定后才参与祖先判断。
2. **发布线**：从每个 first-parent 意义上的最大 tag commit（tip）出发，沿 `git rev-list --first-parent <tip>` 收集链上的 tag，顺序为新到旧。两条 tag 同线当且仅当它们的 commit 存在 first-parent 祖先关系，不能只用普通 `merge-base --is-ancestor`。
3. **线内定序**：顺序完全由提交拓扑决定，不使用 creatordate。tagger date 与拓扑相反、backport 晚打 tag 都不影响结果。同一 commit 上的多个 tag 全部保留，按 tag 名确定性排序。
4. **首次包含**：在一条发布线上，沿新→旧查找包含修复 commit 的 tag（tag 的 commit 是修复 commit 的后代）。最早包含的位置即该线的修复版本，其后第一个不含修复的 tag 即上一个缺陷版本。没有 tag 或 tag 不包含修复时返回空。
5. **多发布线**：`merge` 把维护分支合入主干后，两条线仍分别计算。同一修复进入多条发布线时每条线给出自己的首次包含版本；结果不同则 `AMBIGUOUS_LINES=yes`，`FIRST_CONTAINING_TAG` 留空，逐线结果写入 `RELEASE_LINES`，不得跨线比较版本号。

## 输出字段

版本归属（`version_attribution`）：

| 变量 | 含义 |
|---|---|
| `FIRST_CONTAINING_TAG` / `FIRST_CONTAINING_DATE` | 发布线唯一时的首次包含版本与 creatordate |
| `PREVIOUS_TAG` | 同发布线上紧邻的上一个缺陷版本 |
| `ALSO_CONTAINING_TAGS` | 其它发布线各自的首次包含版本 |
| `RELEASE_LINES` | 每条包含修复的发布线明细（tip、修复版本、上一个缺陷版本） |
| `AMBIGUOUS_LINES` | `yes` 表示多条发布线结果不同 |
| `RELEASE_LINE_COUNT` | 包含修复的发布线条数 |
| `BRANCHES_CONTAINING` | 包含修复的分支 |

版本维度判定（`version_bisect.sh`）把每个版本的状态区分为 `VERIFIED_BAD`、`VERIFIED_GOOD`、`UNKNOWN`。归约字段：

| 字段 | 含义 |
|---|---|
| `ATTRIBUTION_STATUS` | `VERIFIED` / `UNKNOWN_GAP` / `NO_VERIFIED_BAD` / `NO_VERIFIED_GOOD` / `REGRESSION` / `MULTIPLE_RELEASE_LINES` / `HEURISTIC_ONLY` |
| `FIX_VERSION` | 仅在 `ATTRIBUTION_STATUS=VERIFIED` 时非空：首个 `VERIFIED_GOOD` 之前全部为 `VERIFIED_BAD`，且之后没有 `VERIFIED_BAD` |
| `EARLIEST_VERIFIED_GOOD` | 序列中最早已验证修复的版本（即使存在缺口或回归） |
| `LAST_VERIFIED_BAD` | 序列中最后一个已验证仍含缺陷的版本 |
| `UNKNOWN_GAP` | 最早 GOOD 之前无法判定的版本（无 GOOD 时列出所有 UNKNOWN） |
| `FIX_VERSION_RANGE` | 由最后已验证坏版本到最早已验证好版本构成的候选区间 |
| `REGRESSION` / `REGRESSION_VERSIONS` | GOOD 之后再次出现 VERIFIED_BAD 时标记 |
| `AUTO_CRITERION` / `AUTO_TABLE` / `AUTO_EARLIEST_CHANGED` | 仅自动判据模式输出：代码比较结果为 `UNCHANGED` / `CHANGED` / `UNKNOWN`，不等同于缺陷状态 |

状态判定示例：

| 版本状态序列 | ATTRIBUTION_STATUS | FIX_VERSION |
|---|---|---|
| BAD → GOOD | `VERIFIED` | GOOD |
| BAD → BAD → GOOD | `VERIFIED` | GOOD |
| BAD → UNKNOWN → GOOD | `UNKNOWN_GAP` | 空，区间为 BAD..GOOD |
| UNKNOWN → GOOD | `NO_VERIFIED_BAD` | 空 |
| GOOD → GOOD | `NO_VERIFIED_BAD` | 空 |
| BAD → UNKNOWN → UNKNOWN | `NO_VERIFIED_GOOD` | 空 |
| BAD → GOOD → BAD | `REGRESSION` | 空 |
| 仅自动代码比较（任意 CHANGED/UNCHANGED） | `HEURISTIC_ONLY` | 空 |

## 自动判据的边界

只提供 `--path` 而不提供 `--contains` / `--sym` / `--missing` / `--run-cmd` 时，脚本对每个路径分别从坏版本提取基线，并在后续版本比较该路径的代码片段是 `UNCHANGED` 还是 `CHANGED`。代码片段变化只能说明发生改动，不能证明缺陷消失（增加日志、注释、格式化或重构都可能改变片段而缺陷仍在）；因此这种情况下：

- 逐版本状态一律保持 `UNKNOWN`；
- `ATTRIBUTION_STATUS=HEURISTIC_ONLY`，`FIX_VERSION` 为空；
- 只输出 `AUTO_CRITERION=HEURISTIC_ONLY`、`AUTO_TABLE=tag=CHANGED/UNCHANGED,...` 与 `AUTO_EARLIEST_CHANGED` 作为候选筛查线索。

要输出 `FIX_VERSION`，必须使用显式判据（`--contains` / `--sym` / `--missing` 或路径绑定形式 `--*-path PATH=VALUE`）或 `--run-cmd`，并满足对应的证据条件。

## 多路径判据语义

- 全局 `--contains` / `--sym`：坏版本中任一候选路径存在该文本才有效；后续任一候选路径仍含它即 BAD，全部不含且路径均可读才满足。
- 全局 `--missing`：坏版本中所有候选路径都不含它才有效；后续任一候选路径出现它即满足，不能要求每个路径都出现。
- 路径绑定 `--contains-path PATH=TEXT`、`--sym-path PATH=SYM`、`--missing-path PATH=TEXT`：判据只作用于指定路径，不同路径可绑定不同判据；绑定路径会自动加入检查路径集合。`--range-path PATH=S,E` 为自动比较的指定路径设置行范围。
- 多个判据之间为 AND：任一判据明确不满足为 BAD；否则任一检查路径不可读/无法确认为 UNKNOWN；全部满足才为 GOOD。文件被删除、重命名或无法读取时不得判为 GOOD。

多发布线时脚本输出 `RELEASE_LINE_COUNT`、每条线的 `LINE_i_*` 字段，以及顶层 `ATTRIBUTION_STATUS=MULTIPLE_RELEASE_LINES` 与空 `FIX_VERSION`。

## 输出示例

单发布线：

```text
首次包含该修复的发布版本: v1.1.0  (2026-11-16)
上一个发布版本（仍含此缺陷）: v1.0.0
  发布线 1（tip v1.1.0）: 修复版本=v1.1.0  上一个含缺陷版本=v1.0.0
```

多发布线：

```text
首次包含该修复的发布版本: (存在多条发布线，逐线结果见下)
⚠ 该修复被**多条发布线**包含（主干 + 维护分支），各线版本归属如下：
  发布线 1（tip v1.0.1）: 修复版本=v1.0.1  上一个含缺陷版本=v1.0.0
  发布线 2（tip v2.0.0）: 修复版本=v2.0.0  上一个含缺陷版本=v1.0.0
```

## 配套检查

```bash
git -C <repo> branch -a --contains <fix>      # 修复在哪些分支
git -C <repo> tag --contains <fix>            # 哪些 tag 包含修复
git -C <repo> log --all --oneline --grep='<issue>' -S'<符号>'
git -C <repo> log --all --oneline --cherry-pick --left-right <main>...<stable>
```

同一个 bug 在主干与维护分支上可能有两个不同的 commit（backport / cherry-pick）。`git patch-id` 只能说明 diff 内容等价，不能说明祖先包含关系；报告时分别给出各 commit 的 sha、分支与版本归属。

## 常见仓库形态

- 维护分支与主干各自发版：按 `good` 所在发布线处理版本序列；`--all-versions` 可同时列出多条线。
- 修复只进入维护分支：结论需说明升级到主干最新版不一定包含该修复。
- 仓库没有 tag：无法给出发布版本号，只能给出 commit 与分支；可用 `git log --oneline --grep='1\.2\.3'` 或 release 分支辅助定位。
- 版本对应 tarball / zip 而非 tag：如实说明 commit 与发行版之间没有可验证的映射。
- 同一 commit 有多个 tag：全部进入序列，首次修复版本按 tag 名升序选规范名称；其余 tag 可在序列中看到。
