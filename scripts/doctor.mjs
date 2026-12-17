#!/usr/bin/env node
// Reelcache 部署自检（零依赖，Node >= 18）
// 用法：node scripts/doctor.mjs
// 环境变量与 web/server.mjs 一致：REELCACHE_HOME / REELCACHE_CONFIG / REELCACHE_CREDENTIALS / REELCACHE_PORT
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(__dirname, '..');
const HOME = process.env.REELCACHE_HOME ? path.resolve(process.env.REELCACHE_HOME) : REPO;
const CFG_PATH = process.env.REELCACHE_CONFIG || path.join(HOME, 'cache-config.json');
const CRED_PATH = process.env.REELCACHE_CREDENTIALS || path.join(HOME, 'alist.credentials.json');
const PORT = Number(process.env.REELCACHE_PORT || 8088);
const WEB_BASE = `http://127.0.0.1:${PORT}`;
// 首页/接口上的默认 AList 端口
let pass = 0; let warns = 0; let fails = 0;

function out(level, name, detail, hint) {
  if (level === 'PASS') pass += 1;
  if (level === 'WARN') warns += 1;
  if (level === 'FAIL') fails += 1;
  const icon = { PASS: '✅', WARN: '⚠️ ', FAIL: '❌', SKIP: '⏭️ ' }[level] || ' ';
  console.log(`${icon} [${level}] ${name}${detail ? ' :: ' + detail : ''}`);
  if (hint) console.log('         ↳ ' + hint);
}

function readJsonFile(p, label) {
  let raw;
  try { raw = fs.readFileSync(p, 'utf8'); }
  catch (e) { out('FAIL', label + ' 存在', `读不到 ${p}（${e.code || e.message}）`, '复制 examples/ 下示例文件并改好配置/凭据'); return null; }
  if (raw.charCodeAt(0) === 0xFEFF) {
    out('FAIL', label + ' 编码', `${p} 含 UTF-8 BOM`, '用无 BOM 的 UTF-8 重写：powershell -NoProfile -Command "$p=\'...\'; [IO.File]::WriteAllText($p, [IO.File]::ReadAllText($p), (New-Object Text.UTF8Encoding($false)))"');
    return null;
  }
  try { return JSON.parse(raw); }
  catch (e) { out('FAIL', label + ' JSON 合法', `${p} 解析失败：${e.message}`, '用 JSON 校验工具检查逗号/引号，或从 examples 重新复制'); return null; }
}

function fetchJson(url, opts = {}, timeoutMs = 8000) {
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), timeoutMs);
  return fetch(url, { ...opts, signal: ctrl.signal })
    .then(async (r) => {
      const text = await r.text();
      let json = null;
      try { json = JSON.parse(text); } catch { /* 非 JSON */ }
      return { status: r.status, json, text };
    })
    .finally(() => clearTimeout(timer));
}

function statfsAt(p) {
  if (!p) return null;
  try {
    const s = fs.statfsSync(p);
    const total = Number(s.blocks) * Number(s.bsize);
    const free = Number(s.bavail) * Number(s.bsize);
    if (total > 0 && Number.isFinite(total)) return { total, free };
  } catch { /* 尝试下一个候选路径 */ }
  return null;
}
function spaceFor(p, drive) {
  const cands = [p];
  const d = String(drive || '').replace(/:$/, '');
  if (d) cands.push(d + ':\\');
  for (const c of cands) { const r = statfsAt(c); if (r) return r; }
  return { total: 0, free: 0 };
}
const gib = (n) => (Number(n) / 1073741824).toFixed(1);

console.log('Reelcache Doctor :: 影仓部署自检');
console.log(`仓库: ${REPO}`);
let cfgPath = CFG_PATH;
if (!fs.existsSync(cfgPath) && !process.env.REELCACHE_CONFIG) {
  const alt = path.join(REPO, 'engine', 'cache-config.json');
  if (fs.existsSync(alt)) { cfgPath = alt; console.log(`提示: 根目录没有 cache-config.json，改用 engine/cache-config.json`); }
}
console.log(`配置: ${cfgPath}`);
console.log('');

// 1. Node
const major = Number(process.versions.node.split('.')[0]);
out(major >= 18 ? 'PASS' : 'FAIL', 'Node.js >= 18', `v${process.versions.node}`, major >= 18 ? '' : '安装 Node 18/20/22 LTS 后重试');

// 2. 配置
const cfg = readJsonFile(cfgPath, 'cache-config.json');
if (cfg) {
  out('PASS', 'cache-config.json 解析', 'ok');
  const need = ['cacheRoot', 'contentDir', 'stateDir', 'alistBase', 'sourceMount', 'cacheMount'];
  const missing = need.filter((k) => cfg[k] == null || cfg[k] === '');
  out(missing.length ? 'FAIL' : 'PASS', '配置必填字段', missing.length ? '缺少: ' + missing.join(', ') : need.join(', '),
    missing.length ? '对照 examples/cache-config.example.json 补齐' : '');
  for (const k of ['contentDir', 'stateDir', 'cacheRoot']) {
    const d = cfg[k];
    if (!d) continue;
    if (!fs.existsSync(d)) {
      out('FAIL', `目录 ${k}`, `不存在: ${d}`, `先创建目录：powershell -NoProfile -Command "New-Item -ItemType Directory -Force '${d}'"`);
      continue;
    }
    try { fs.accessSync(d, fs.constants.W_OK); out('PASS', `目录 ${k} 可写`, d); }
    catch { out('FAIL', `目录 ${k} 可写`, `无写权限: ${d}`, '检查目录权限；以服务运行时确认服务账户对该目录有修改权限'); }
  }
  if (cfg.contentRoots && cfg.contentRoots.length) {
    for (const r of cfg.contentRoots) {
      const sp = spaceFor(String(r.path || ''), String(r.drive || ''));
      if (!sp.total) {
        out('FAIL', `磁盘空间（${r.label || r.drive || r.path}）`, '读不到容量/可用空间', '服务账户可能对盘根无权限；确认 contentRoots.path 真实存在且服务账户可访问');
      } else {
        const okFree = sp.free >= Number(cfg.minFreeGB || 0) * 1073741824;
        out(okFree ? 'PASS' : 'WARN', `磁盘空间（${r.label || r.drive || r.path}）`, `可用 ${gib(sp.free)} GB / 总 ${gib(sp.total)} GB，预留 ${cfg.minFreeGB || 0} GB`);
      }
    }
  }
  if (cfg.alistLog && !fs.existsSync(cfg.alistLog)) {
    out('WARN', 'alistLog 路径', `不存在: ${cfg.alistLog}`, '不影响下载；仅“检测到播放”日志无法读取，可在配置里留空或改成 AList 实际日志路径');
  }
}

// 3. 凭据
const cred = readJsonFile(CRED_PATH, 'alist.credentials.json');
if (cred) {
  const missing = ['BaseUrl', 'Username', 'Password'].filter((k) => !cred[k]);
  out(missing.length ? 'FAIL' : 'PASS', 'alist.credentials.json 字段', missing.length ? '缺少: ' + missing.join(', ') : `BaseUrl=${cred.BaseUrl} Username=${cred.Username}（密码已隐藏）`);
}

// 4. AList 连通性与挂载
if (cfg && cred && cred.BaseUrl && cred.Username && cred.Password) {
  const base = String(cred.BaseUrl).replace(/\/+$/, '');
  try {
    const login = await fetchJson(base + '/api/auth/login', {
      method: 'POST', headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ username: cred.Username, password: cred.Password }),
    });
    const token = login.json && login.json.data && login.json.data.token;
    if (login.status !== 200 || !token) {
      out('FAIL', 'AList 登录', `HTTP ${login.status} ${login.json ? login.json.message : login.text.slice(0, 80)}`, '确认 AList 已启动、BaseUrl/用户名/密码正确（读的是 alist.credentials.json）');
    } else {
      out('PASS', 'AList 登录', base + ' ok');
      const listMount = async (mount, label, critical) => {
        const r = await fetchJson(base + '/api/fs/list', {
          method: 'POST', headers: { 'content-type': 'application/json', authorization: token },
          body: JSON.stringify({ path: mount, password: '', page: 1, per_page: 50 }),
        });
        const j = r.json || {};
        if (j.code === 200 && j.data) {
          const n = (j.data.content || []).length;
          out('PASS', `AList 挂载 ${mount}`, `可列出 ${n} 项` + (n === 0 ? '（目录为空）' : ''));
        } else {
          const msg = j.message || `HTTP ${r.status}`;
          let hint = '检查 AList 里是否已添加对应存储挂载，且路径与配置一致';
          if (/need verify|verify/i.test(msg)) hint = '夸克TV 驱动尚未完成扫码授权：到 AList 管理页 → 存储 → 编辑/禁用再启用完成扫码（只点禁用→启用，不要在编辑页点保存）';
          if (/设备数超限/.test(msg)) hint = '夸克TV 设备数超限：到手机夸克 App「登录设备管理」解绑旧 TV 设备后重试';
          out(critical ? 'FAIL' : 'WARN', `AList 挂载 ${mount}（${label}）`, msg, hint);
        }
      };
      if (cfg.sourceMount) await listMount(cfg.sourceMount, '片源', true);
      if (cfg.cacheMount) await listMount(cfg.cacheMount, '本地缓存', false);
    }
  } catch (e) {
    out('FAIL', 'AList 连通性', `${base} 请求失败：${e.name === 'AbortError' ? '超时' : e.message}`, '确认 AList 已启动、alist.credentials.json 的 BaseUrl 正确');
  }
}

// 5. Web 控制台（可选：未启动时给 SKIP）
try {
  const st = await fetchJson(WEB_BASE + '/api/state', {}, 4000);
  if (st.status !== 200 || !st.json) {
    out('FAIL', 'Web 控制台 /api/state', `HTTP ${st.status}`, `启动控制台：node web\\server.mjs（当前请求 ${WEB_BASE}）`);
  } else {
    const s = st.json;
    out('PASS', 'Web 控制台 /api/state', `端口 ${PORT} 正常`);
    if (Array.isArray(s.disks) && s.disks.length) {
      const bad = s.disks.filter((d) => !(Number(d.totalGB) > 0));
      if (bad.length) out('FAIL', '控制台磁盘统计', bad.map((d) => `${d.label || d.drive}: 总${d.totalGB}GB 可用${d.freeGB}GB`).join('；'), '服务账户下 statfs 失败，升级到包含修复的版本或检查目录权限');
      else out('PASS', '控制台磁盘统计', s.disks.map((d) => `${d.label || d.drive}: 可用 ${d.freeGB} GB / ${d.totalGB} GB`).join('；'));
    }
    try {
      const idx = await fetchJson(WEB_BASE + '/api/index/status', {}, 4000);
      const ij = idx.json || {};
      if (idx.status !== 200 || ij.ok !== true) {
        out('WARN', '影片索引状态', `控制台不支持 /api/index/status（HTTP ${idx.status}）`, '升级控制台后可用；旧版可看片库是否为空');
      } else if (ij.indexing) {
        out('PASS', '影片索引', `正在建立索引：已扫 ${ij.progress ? ij.progress.dirs : 0} 目录 / ${ij.progress ? ij.progress.found : 0} 部`);
      } else if (ij.videos > 0) {
        out('PASS', '影片索引', `${ij.videos} 个视频，构建于 ${ij.builtAt || '未知'}`);
      } else {
        const err = ij.progress && ij.progress.error;
        out('WARN', '影片索引', err ? ('不可用：' + err) : '片库为空', '打开控制台片库页点「重建索引」；若仍为空，检查 AList 片源挂载是否可列出影片');
      }
    } catch { out('WARN', '影片索引状态', '旧版控制台没有 /api/index/status', '升级控制台后可用'); }
  }
} catch (e) {
  out('SKIP', 'Web 控制台', `未运行（${WEB_BASE} 连接失败）`, '启动：node web\\server.mjs；若已用服务/计划任务托管，确认服务已启动');
}

console.log('');
console.log(`SUMMARY: pass=${pass} warn=${warns} fail=${fails}`);
if (fails > 0) {
  console.log('有失败项：先按提示修复，再重新运行 node scripts\\doctor.mjs');
  process.exit(1);
}
console.log(fails === 0 ? 'Doctor 通过：可以打开控制台使用；WARN 项建议顺手处理。' : '');
process.exit(0);
