# Git 取证命令语义

示例假设 `REPO`、问题版本 `A`、修复版本 `B` 已定位。

## 版本锚点

```bash
git -C $REPO rev-parse --verify 'v1.2.3^{commit}'   # annotated tag 解引用到 commit
git -C $REPO rev-parse --verify 'HEAD^{commit}'
git -C $REPO merge-base A B
git -C $REPO rev-list --count A..B
```

分支名与 tag 都必须解析到 commit。annotated tag 的 `objectname` 是 tag 对象 SHA，祖先判断前必须使用 `^{commit}` 或 `refs/tags/...^{commit}`。tag 指向非 commit 对象（blob/tree）时不是发布版本。

## tag 与发布线

```bash
# 一次列出所有 tag，并区分 lightweight / annotated
git -C $REPO for-each-ref \
  --format='%(refname:short)%09%(objecttype)%09%(objectname)%09%(*objecttype)%09%(*objectname)' \
  refs/tags

# 包含某个 commit 的 tag / 分支
git -C $REPO tag --contains <fix>
git -C $REPO branch -a --contains <fix>

# first-parent 链上的 tag（拓扑序，新→旧）
git -C $REPO rev-list --first-parent <tip>
```

- `creatordate` 只用于展示日期，不能用于排序或确定版本先后。
- 判断 tag 是否在同一发布线必须检查 first-parent 关系；普通 `merge-base --is-ancestor` 会被 merge 混淆。
- 多个 tag 指向同一 commit 时都保留，按 tag 名排序得到确定性结果。

## 行级追溯：`git log -L`

```bash
git -C $REPO log -L 100,140:src/foo.c A..B
git -C $REPO log -L :func_name:src/foo.c A..B
```

`-L` 不能与 `--follow` 同时使用，行号以起始提交侧为准，并自行跟踪行漂移。函数识别对缩进语言可能失败，失败时改用行范围。

## blame

```bash
git -C $REPO blame --line-porcelain A -- src/foo.c
git -C $REPO blame --line-porcelain B -- src/foo.c
```

使用 `--line-porcelain` 获得 40 位完整 SHA，避免默认格式的 `^` 边界前缀。blame 反映最后一次触碰；行号会漂移，比较两版时应按行内容锚定后再看归属。

## pickaxe：`-S` 与 `-G`

```bash
git -C $REPO log --oneline -S'symbol' A..B -- src/foo.c
git -C $REPO log --oneline -G'regex'  A..B -- src/foo.c
```

| 场景 | `-S` | `-G` |
|---|---|---|
| 增删宏、函数、字段 | 命中 | 可能命中 |
| `if (p)` → `if (p != NULL)` | 不命中 | 命中 |
| 常量值修改 | 不命中 | 命中 |
| 跨行重排 | 不命中 | 通常不命中，靠 -L/blame |

`-S` 的参数是字面字符串；`-G` 使用 POSIX ERE，括号等元字符需要转义。pickaxe 会穿过 merge 比较树内容变化。命中过多时限定路径或改用报错中的高特异字面量。

## message 搜索

```bash
git -C $REPO log --oneline --grep='#1234' -i A..B
git -C $REPO log --oneline --grep='fix' --grep='null' --all-match A..B
git -C $REPO log --oneline --grep='error: null divisor' -F A..B
```

裸数字容易误伤行号或版本号，优先 `#1234` 与固定串。message 命中只是候选线索，不能单独证明修复。

## 查看提交

```bash
git -C $REPO show -m --first-parent <merge>
git -C $REPO show -w <c> -- src/foo.c        # 为空即纯空白改动
git -C $REPO show --stat --find-renames <c>
git -C $REPO show <c>^:src/foo.c
```

merge 提交不带 `-m` 时默认不展开 diff，容易误判为无改动。

## 历史完整性

```bash
git -C $REPO rev-parse --is-shallow-repository
git -C $REPO rev-list --count HEAD
git -C $REPO log --follow --name-status -- src/foo.c
```

浅克隆会让 blame、pickaxe、merge-base 失真。rebase 或 squash 之后原始修复 commit 可能已不存在，只能定位到包含修复的首个发布 tag，并在结论中说明。

## Windows / Git Bash

- 路径使用正斜杠，优先 `git -C <repo>`。
- `-S`、`-G`、`--grep` 用单引号包裹。
- 非 ASCII 路径受 `core.quotepath` 影响，解析 `--name-only` 时使用 `-c core.quotepath=false` 或 `-z`。
- 进程替换与 `mktemp` 在 Git Bash 可用；系统可能没有 `timeout` 命令，脚本使用 bash 进程组实现超时。
