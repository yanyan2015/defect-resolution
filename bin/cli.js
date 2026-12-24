#!/usr/bin/env node
/**
 * defect-resolution —— 多 harness 安装器（npm bin 入口）。
 *
 * 用法：
 *   npx @yanyan2015/defect-resolution install                 # 自动探测本机装了哪些 harness
 *   npx @yanyan2015/defect-resolution install --target=all    # 全部安装
 *   npx @yanyan2015/defect-resolution install --target=codex,gemini
 *   npx @yanyan2015/defect-resolution list                    # 看支持哪些 harness
 *   npx @yanyan2015/defect-resolution uninstall               # 卸载
 *   npx @yanyan2015/defect-resolution --help                  # 帮助
 *
 * 设计（对齐 @colbymchenry/codegraph 的模式）：
 *   npm i -g @yanyan2015/defect-resolution 装包 → defect-resolution install 装进 agent。
 *   npx 则一步到位（临时下载 + 运行）。
 *
 * 与 codegraph 的差别：codegraph 装的是 **MCP server**（常驻进程），
 * 本工具装的是 **skill 文件**（markdown + 脚本）。所以落点不是 mcpServers 配置，
 * 而是 skill 目录 + 各 harness 的指令文件（AGENTS.md / GEMINI.md / CLAUDE.md …）。
 *
 * 只做文件复制与指令文件追加，不联网、不执行仓库内容、不改 PATH。
 * skill 运行时依赖 git/bash，与 Node 无关 —— 这里只是搬运工。
 */
'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawnSync } = require('child_process');
const { HARNESSES, SKILL_NAME, ids, select, home } = require('./harnesses');

// 输出被管道下游提前关闭（例如 `| grep -q`、`| head`）时，Node 默认会抛出
// EPIPE 并退出；在 GitHub Actions 的 `bash -eo pipefail` 下这会让流水线失败。
// 下游已经拿到足够内容，这里安静退出即可。
for (const stream of [process.stdout, process.stderr]) {
  stream.on('error', (err) => {
    if (err && err.code === 'EPIPE') process.exit(0);
    throw err;
  });
}

// 包根（package.json 所在目录）；npx / 全局安装 / 本地 node bin/cli.js 三种方式都成立
const PKG_ROOT = path.resolve(__dirname, '..');
const SKILL_DIR = home('.claude', 'skills', SKILL_NAME);

// 安装的文件清单（与 install.ps1 保持一致）
const ITEMS = [
  'SKILL.md',
  'scripts',
  'references',
  '.claude-plugin',
  'LICENSE',
  'README.md',
];

// 指令文件里插入的段落用一对标记包起来 —— 卸载时能精确移除自己写的那段，
// 不会误删用户在同一文件里写的其它内容。
const MARK_BEGIN = '<!-- defect-resolution:begin -->';
const MARK_END = '<!-- defect-resolution:end -->';

function log(msg) { process.stdout.write(msg + '\n'); }
function ok(msg) { log(`  \x1b[32m✓\x1b[0m ${msg}`); }
function warn(msg) { log(`  \x1b[33m!\x1b[0m ${msg}`); }
function die(msg) {
  process.stderr.write(`ERROR: ${msg}\n`);
  process.exit(1);
}

function rmrf(p) {
  fs.rmSync(p, { recursive: true, force: true });
}

function copyItem(name) {
  const src = path.join(PKG_ROOT, name);
  if (!fs.existsSync(src)) {
    warn(`跳过（包内不存在）：${name}`);
    return;
  }
  const dst = path.join(SKILL_DIR, name);
  rmrf(dst);
  fs.cpSync(src, dst, { recursive: true });
  ok(`已安装 ${name}`);
}

// 检测某个可执行文件是否存在且能跑。
//
// 关键：必须用**命令 + 参数数组**分开传，不能把 "git --version" 拼成一个字符串。
// 拼成字符串时，非 Windows 平台上 spawnSync 会把它当成**可执行文件名**
// （而不是命令 + 参数），结果永远是"找不到命令" —— 明明装了 git 也报缺失。
function probeCommand(cmd, args) {
  try {
    const r = spawnSync(cmd, args, {
      encoding: 'utf8',
      // Windows 上需要 shell 才能找到 .exe/.cmd（PATHEXT）；
      // POSIX 上不能用 shell，否则会有引号/通配符注入风险。
      shell: process.platform === 'win32',
      windowsHide: true,
    });
    if (r.error) return { ok: false, output: '', error: r.error };
    if (r.status !== 0) return { ok: false, output: (r.stdout || '').trim(), error: null };
    return { ok: true, output: (r.stdout || '').trim(), error: null };
  } catch (e) {
    return { ok: false, output: '', error: e };
  }
}

// skill 运行时依赖检查 —— 只提示，不阻断（安装仍可完成）
function checkRuntime() {
  const isWindows = process.platform === 'win32';

  const git = probeCommand('git', ['--version']);
  if (git.ok) {
    ok(git.output);
  } else {
    warn('未找到 git —— 取证脚本依赖 git 2.20+，请先安装：https://git-scm.com');
  }

  const bash = probeCommand('bash', ['--version']);
  if (bash.ok) {
    ok(bash.output.split('\n')[0].trim());
  } else {
    if (isWindows) {
      warn('未找到 bash —— Windows 需要 Git for Windows 自带的 Git Bash：https://git-scm.com/download/win');
      log('        （或改用仓库里的 install.ps1，它会配置 PATH）');
    } else {
      warn('未找到 bash —— 脚本需要 bash 3.2+');
    }
  }
}

// 写安装标记 —— 卸载时靠它确认"这个目录确实是本工具的"。
// 与 install.ps1 用同一个文件名，但字段名不同（各写各的，卸载时各读各的）。
function writeMarker() {
  const markerPath = path.join(SKILL_DIR, MARKER);
  const meta = {
    installedAt: new Date().toISOString(),
    installer: 'npm (@yanyan2015/defect-resolution)',
    packageRoot: PKG_ROOT,
    targetDir: SKILL_DIR,
    nodeVersion: process.version,
    platform: process.platform,
  };
  try {
    fs.writeFileSync(markerPath, JSON.stringify(meta, null, 2) + '\n', 'utf8');
    ok(`已写入 ${MARKER}`);
  } catch (e) {
    warn(`写入安装标记失败（卸载时将无法自动确认目录归属）：${e.message}`);
  }
}

// 安装标记文件名（与 install.ps1 共用同一套判定）
const MARKER = '.install-info.json';

// 目标目录是否是**本工具管理的**安装目录。
//
// 卸载要递归删除整个目录，所以必须有"这个目录确实是本工具的"这一层确认 ——
// 不能因为"目录里有个 SKILL.md"就删。判据：
//   1. 存在 .install-info.json 且能解析；
//   2. 其中的 targetDir 与当前目标一致（指向同一个目录）。
// 没有有效标记 → 拒绝删除，只提示用户手动处理。
function isManagedInstallDir(dir) {
  const markerPath = path.join(dir, MARKER);
  if (!fs.existsSync(markerPath)) return false;
  try {
    const meta = JSON.parse(fs.readFileSync(markerPath, 'utf8'));
    if (!meta || typeof meta !== 'object') return false;
    if (meta.targetDir) {
      const a = path.resolve(String(meta.targetDir));
      const b = path.resolve(dir);
      if (path.normalize(a) !== path.normalize(b)) return false;
    }
    return true;
  } catch (e) {
    warn(`安装元信息无法解析（视为非本工具管理的目录，不删除）：${e.message}`);
    return false;
  }
}

function install() {
  const target = (process.argv[3] || 'auto').replace(/^--target=?/, '');
  let targets;
  try {
    targets = select(target);
  } catch (e) {
    die(e.message);
  }
  if (targets.length === 0) {
    log('没有检测到任何已安装的 harness。');
    log(`可选：--target=all（全部安装）或 --target=<id>（指定，见 \`defect-resolution list\`）`);
    return;
  }

  // ① 先装 skill 本体（所有 harness 共用一份 —— 只有 Claude Code 有 skill 体系，
  //    其它 harness 通过指令文件知道去哪找这份脚本）。
  log(`安装 defect-resolution skill → ${SKILL_DIR}`);
  if (!fs.existsSync(SKILL_DIR)) {
    fs.mkdirSync(SKILL_DIR, { recursive: true });
    ok('已创建目标目录');
  }
  for (const item of ITEMS) copyItem(item);
  ok('安装完成');
  writeMarker();

  // ② 逐个 harness 写指令文件
  for (const h of targets) {
    log('');
    log(`→ ${h.name}`);
    try {
      for (const f of h.files()) {
        if (f.kind === 'instructions') {
          writeInstructions(f.path, h);
        }
      }
    } catch (e) {
      warn(`${h.name}: ${e.message}`);
    }
    if (h.note) log(`        ${h.note}`);
  }

  checkRuntime();
  log('');
  log('  使用方式（重启对应 agent 后生效）：');
  log('');
  log('   帮我确认这个 bug 是在哪个版本、哪次提交修好的：');
  log('   仓库：<本地目录 或 https://github.com/owner/repo.git>');
  log('   问题版本：v1.0.0   修复版本：v2.0.0（不清楚时可省略）');
  log('   报错：<粘贴错误日志>');
  log('   出问题的地方：<文件:行范围>');
  log('');
}

/**
 * 往 harness 的指令文件里追加一段本工具的指引。
 *
 * 幂等：同一段内容重复安装不会重复追加 —— 先删掉旧的标记段再写新的。
 * 安全：**只动标记段**，文件里用户自己写的其它内容原样保留。
 * 目录不存在时不自动创建（copilot 那种"当前目录没有 .github"的情况，
 * 静默建目录反而会让用户以为装到了别的地方）。
 */
function writeInstructions(file, harness) {
  const dir = path.dirname(file);
  if (!fs.existsSync(dir)) {
    if (harness.id === 'copilot') {
      warn(`跳过 ${file}（目录 ${dir} 不存在；如需在**当前项目**启用 Copilot 指引，先创建该目录）`);
      return;
    }
    fs.mkdirSync(dir, { recursive: true });
  }

  const body = buildInstructionBody(harness);
  let existing = '';
  if (fs.existsSync(file)) {
    existing = fs.readFileSync(file, 'utf8');
  }
  const stripped = stripMarkedSection(existing);
  const next = stripped.trimEnd() + (stripped.trim() ? '\n\n' : '') + body + '\n';
  fs.writeFileSync(file, next, 'utf8');
  ok(`已写入指引 → ${file}`);
}

/** 指令文件里要插入的内容（标记段）。 */
function buildInstructionBody(harness) {
  const bashScript = path.join(SKILL_DIR, 'scripts');
  return `${MARK_BEGIN}
## Defect Resolution（缺陷归因）

本机已安装 defect-resolution —— 从 Git 历史取证，确认某个 bug 是在
**哪个版本、哪次 commit** 修好的；也能定位非开源的本地代码。

skill 文件位置：\`${SKILL_DIR}\`

### 什么时候用

用户给出**报错信息 + 出问题的代码路径**，问"这个 bug 哪个版本修好的"、
"是哪个 commit 修的"、"这个报错为什么消失了"时用。
不要用来写新修复、做代码评审、或回答纯粹的 blame 作者归属问题。

### 怎么调

脚本在 \`${bashScript}\`，用 bash 调用（Windows 上用 Git Bash）：

\`\`\`bash
# 1) 版本维度：先确定 bug 在哪个发布版本消失
bash "${bashScript}/version_bisect.sh" <repo> <坏版本> [<好版本>|-] \\
  --path <file> --contains '<报错现场文本>'

# 2) 提交维度：在收窄后的区间里定位具体 commit
bash "${bashScript}/collect.sh" <repo> <A> <B> --path <file> --sym '<符号>'

# 3) 验证：至少两种方法交叉验证
bash "${bashScript}/verify.sh" <repo> <candidate> --A <坏版本> --B <好版本> \\
  --path <file> --sym '<符号>'
\`\`\`

**好版本可省略或写成 \`-\`**（用户不清楚问题是否已修复）—— 按仓库最新代码处理。
若最新代码上问题仍然存在，会生成社区 issue 草稿（开源）或修改建议（私有）。

### 判据约定（重要）

\`--run-cmd\` 的退出码是三态：**0 = 缺陷仍在 / 1 = 缺陷已消失 / 125 或其它 = 无法判断**。
非 0 退出码**不等于**"修好了" —— 编译器没装、依赖缺失也是非 0。
\`--run-cmd\` 会执行用户提供的 shell 命令，只对信任的仓库使用。

完整流程与参数见 \`${SKILL_DIR}/SKILL.md\`。
${MARK_END}`;
}

/** 把文件里本工具写的标记段删掉，保留其余内容。 */
function stripMarkedSection(text) {
  if (!text) return '';
  const start = text.indexOf(MARK_BEGIN);
  if (start === -1) return text;
  const end = text.indexOf(MARK_END, start);
  if (end === -1) return text;
  const before = text.slice(0, start);
  const after = text.slice(end + MARK_END.length);
  return (before + after).replace(/\n{3,}/g, '\n\n');
}

/** 列出支持的 harness 与它们的落点。 */
function listHarnesses() {
  log('支持的 harness：\n');
  for (const h of HARNESSES) {
    let detected = false;
    try { detected = h.detect(); } catch (e) { /* 探测失败就当没装 */ }
    const files = h.files().map(f => f.path).join('\n      ');
    log(`  ${h.id.padEnd(9)} ${h.name}`);
    log(`      本机状态: ${detected ? '已安装' : '未检测到'}`);
    log(`      落点: ${files}`);
    if (h.note) log(`      ${h.note}`);
    log('');
  }
  log(`用法：defect-resolution install --target=<id>[,<id>...]`);
  log(`      --target=auto  自动探测（默认）`);
  log(`      --target=all   全部安装`);
}

function uninstall() {
  if (!fs.existsSync(SKILL_DIR)) {
    log(`${SKILL_DIR} 不存在，无需卸载`);
  } else {
    // 安全：只删本工具自己装的目录
    if (!isManagedInstallDir(SKILL_DIR)) {
      warn(`${SKILL_DIR} 不是本工具的安装目录（缺少有效的 ${MARKER}）—— 已拒绝递归删除。`);
      log('        如确认要删除，请手动处理该目录。');
      process.exitCode = 1;
    } else {
      rmrf(SKILL_DIR);
      log(`已卸载：${SKILL_DIR}`);
    }
  }

  // 同时把各 harness 指令文件里本工具写的标记段清掉 ——
  // 不然卸载之后 agent 还会照着指引去找已经不存在的脚本。
  for (const h of HARNESSES) {
    for (const f of h.files()) {
      if (f.kind !== 'instructions') continue;
      try {
        if (!fs.existsSync(f.path)) continue;
        const text = fs.readFileSync(f.path, 'utf8');
        if (text.indexOf(MARK_BEGIN) === -1) continue;
        const stripped = stripMarkedSection(text).trimEnd() + '\n';
        fs.writeFileSync(f.path, stripped, 'utf8');
        ok(`已移除指引 → ${f.path}`);
      } catch (e) {
        warn(`无法更新 ${f.path}：${e.message}`);
      }
    }
  }
}

function showHelp() {
  log(`defect-resolution —— 开源软件缺陷归因 skill（多 harness）

用法：
  defect-resolution install                    安装（默认自动探测已安装的 harness）
  defect-resolution install --target=all       全部安装
  defect-resolution install --target=codex,gemini  指定 harness
  defect-resolution list                       列出支持的 harness 与落点
  defect-resolution uninstall                  卸载（同时清掉各 harness 的指引）
  defect-resolution --help                     本帮助

一步到位（无需全局安装）：
  npx @yanyan2015/defect-resolution install

或先全局安装再运行：
  npm i -g @yanyan2015/defect-resolution
  defect-resolution install

支持的 harness：${ids().join(', ')}

skill 本体：${PKG_ROOT}
安装器只复制文件与追加指令文件 —— 不联网、不改 PATH、不发送任何数据。
skill 运行时依赖 git 与 bash（与 Node 无关）。`);
}

const cmd = (process.argv[2] || '').replace(/^--?/, '').toLowerCase() || 'help';
switch (cmd) {
  case 'install': install(); break;
  case 'uninstall': uninstall(); break;
  case 'list': listHarnesses(); break;
  case 'help': showHelp(); break;
  default: die(`未知命令: ${process.argv[2]}（可用: install / uninstall / list / --help）`);
}
