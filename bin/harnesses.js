#!/usr/bin/env node
/**
 * harnesses.js —— 支持的 agent harness 清单（单一事实来源）。
 *
 * 设计取舍：本工具是一个 **skill**（一份 markdown + 一组脚本），不是 MCP server。
 * 所以接入方式与 codegraph 不同：
 *   · codegraph 装的是 MCP server（stdio 进程），各 harness 要写 mcpServers 配置；
 *   · 我们装的是**文件**（skill 目录 + 指令文件），不写进程配置。
 *
 * 因此每个 harness 有两类落点：
 *   1. skill 目录 —— harness 支持 skill/插件体系时装进去（目前只有 Claude Code 有）。
 *   2. 指令文件 —— harness 在启动时会自动读的 markdown（AGENTS.md / GEMINI.md /
 *      CLAUDE.md / copilot-instructions.md …），把 skill 的位置和用法写进去。
 *
 * 这样即使某个 harness 完全不认识 skill 体系，只要它读指令文件，
 * agent 也能知道"本机装了 defect-resolution，脚本在哪、怎么调"。
 *
 * 新增 harness 时：在下面表里加一条，写明路径解析方式即可。
 * cli.js 不需要改。
 */
'use strict';

const os = require('os');
const path = require('path');
const fs = require('fs');

const SKILL_NAME = 'defect-resolution';

/** 展开 ~/ —— 用 os.homedir()，尊重 HOME / USERPROFILE 的覆盖（CI 里靠这个隔离）。 */
function home(...parts) {
  return path.join(os.homedir(), ...parts);
}

/** 展开 $ENV_VAR —— 读环境变量，未设置时回退到默认值。 */
function envHome(varName, ...fallbackParts) {
  const v = process.env[varName];
  if (v && String(v).trim()) return path.resolve(v);
  return home(...fallbackParts);
}

/**
 * 每条记录：
 *   id          —— 命令行用的稳定标识（--target=claude,codex）
 *   name        —— 显示名
 *   detect()    —— 本机是否装了这个 harness（存在性检查，不执行任何程序）
 *   files()     —— 要写入的文件：[{ path, kind, exists }]
 *                   kind = 'skill-dir' | 'instructions'
 *   note        —— 用户可见的补充说明（例如"装完要重启"、"需要手工加一行"）
 *
 * 为什么不直接写 mcpServers？因为本工具没有常驻进程。
 * 指令文件里会写明"脚本在 X，用 bash 调"，这是最稳的接入方式。
 */
const HARNESSES = [
  {
    id: 'claude',
    name: 'Claude Code',
    detect() {
      return fs.existsSync(home('.claude'));
    },
    files() {
      return [
        { path: home('.claude', 'skills', SKILL_NAME), kind: 'skill-dir' },
        { path: home('.claude', 'CLAUDE.md'), kind: 'instructions' },
      ];
    },
    note: 'skill 目录 + 全局 CLAUDE.md 指引；重启 Claude Code 后生效。',
  },
  {
    id: 'codex',
    name: 'Codex CLI',
    detect() {
      return fs.existsSync(envHome('CODEX_HOME', '.codex'));
    },
    files() {
      return [
        { path: path.join(envHome('CODEX_HOME', '.codex'), 'AGENTS.md'), kind: 'instructions' },
      ];
    },
    note: '写入 AGENTS.md（Codex 读取的全局指引）。',
  },
  {
    id: 'gemini',
    name: 'Gemini CLI',
    detect() {
      return fs.existsSync(home('.gemini'));
    },
    files() {
      return [
        { path: home('.gemini', 'GEMINI.md'), kind: 'instructions' },
      ];
    },
    note: '写入 ~/.gemini/GEMINI.md；用 /memory reload 或重启后生效。',
  },
  {
    id: 'qwen',
    name: 'Qwen Code',
    detect() {
      return fs.existsSync(envHome('QWEN_HOME', '.qwen'));
    },
    files() {
      return [
        { path: path.join(envHome('QWEN_HOME', '.qwen'), 'QWEN.md'), kind: 'instructions' },
      ];
    },
    note: '写入 QWEN.md 指引。',
  },
  {
    id: 'kimi',
    name: 'Kimi Code',
    detect() {
      return fs.existsSync(envHome('KIMI_CODE_HOME', '.kimi-code'));
    },
    files() {
      return [
        { path: path.join(envHome('KIMI_CODE_HOME', '.kimi-code'), 'AGENTS.md'), kind: 'instructions' },
      ];
    },
    note: '写入 AGENTS.md 指引。',
  },
  {
    id: 'dsh',
    name: 'DeepSeek Harness (dsh)',
    detect() {
      return fs.existsSync(envHome('DSH_HOME', '.dsh'));
    },
    files() {
      return [
        { path: path.join(envHome('DSH_HOME', '.dsh'), 'AGENTS.md'), kind: 'instructions' },
      ];
    },
    note: '写入 AGENTS.md 指引。',
  },
  {
    id: 'opencode',
    name: 'opencode',
    detect() {
      return fs.existsSync(home('.opencode'));
    },
    files() {
      return [
        { path: home('.opencode', 'AGENTS.md'), kind: 'instructions' },
      ];
    },
    note: '写入 AGENTS.md 指引。',
  },
  {
    id: 'hermes',
    name: 'Hermes Agent',
    detect() {
      return fs.existsSync(home('.hermes'));
    },
    files() {
      return [
        { path: home('.hermes', 'AGENTS.md'), kind: 'instructions' },
      ];
    },
    note: '写入 AGENTS.md 指引。',
  },
  {
    id: 'copilot',
    name: 'GitHub Copilot（VS Code / JetBrains）',
    detect() {
      // Copilot 的配置随 IDE 走，没有统一的用户目录。
      // 不探测 —— 只有用户显式 --target=copilot 才安装。
      return false;
    },
    files() {
      // 项目级指引（copilot 没有全局用户级 markdown 配置位置）。
      // 这里给的是"当前仓库"的路径，用户按需拷到各自项目里。
      return [
        { path: path.join(process.cwd(), '.github', 'copilot-instructions.md'), kind: 'instructions' },
      ];
    },
    note: 'Copilot 没有全局 markdown 配置位置，只能写到**项目**里（.github/copilot-instructions.md）。'
        + ' 需要用户显式 --target=copilot 才会写，且只写当前目录。',
  },
];

/** 所有 harness 的 id 列表（帮助文本用）。 */
function ids() {
  return HARNESSES.map(h => h.id);
}

function get(id) {
  return HARNESSES.find(h => h.id === id) || null;
}

/** 解析 --target=auto|all|none|id,id,... 为 harness 列表。 */
function select(target) {
  const t = (target || 'auto').trim();
  if (t === 'none') return [];
  if (t === 'all') return HARNESSES.slice();
  if (t === 'auto') return HARNESSES.filter(h => {
    try { return h.detect(); } catch (e) { return false; }
  });
  const wanted = t.split(',').map(s => s.trim()).filter(Boolean);
  const out = [];
  for (const w of wanted) {
    const h = get(w);
    if (!h) {
      const err = new Error(`未知的 harness: ${w}（可选：auto / all / ${ids().join(', ')}）`);
      err.code = 'UNKNOWN_TARGET';
      throw err;
    }
    out.push(h);
  }
  return out;
}

module.exports = { HARNESSES, SKILL_NAME, ids, get, select, home, envHome };
