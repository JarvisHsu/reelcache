// 影片缓存管理页 —— 零依赖 Node 服务
// 只做三件事：读状态、管片单、删缓存。不做上传、不做代理。
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { execFile, spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { winSafeSegment, safeLocalPath, toLongPath, videoExtsOf } from './path-safe.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
// 部署根目录：默认是仓库根（web/ 的上一层）。可用 REELCACHE_HOME 指到别处。
const CACHE_DIR = process.env.REELCACHE_HOME
  ? path.resolve(process.env.REELCACHE_HOME)
  : path.resolve(__dirname, '..');
const CONFIG_PATH = process.env.REELCACHE_CONFIG || path.join(CACHE_DIR, 'cache-config.json');
const CRED_PATH = process.env.REELCACHE_CREDENTIALS || path.join(CACHE_DIR, 'alist.credentials.json');
const PORT = Number(process.env.REELCACHE_PORT || 8088);
const HOST = process.env.REELCACHE_HOST || '0.0.0.0';

// ---------------------------------------------------------------- 基础工具

function loadConfig() {
  return JSON.parse(fs.readFileSync(CONFIG_PATH, 'utf8'));
}

function readJson(p, fallback) {
  try {
    const t = fs.readFileSync(p, 'utf8');
    if (!t.trim()) return fallback;
    return JSON.parse(t);
  } catch {
    return fallback;
  }
}

function writeJson(p, obj) {
  const tmp = p + '.tmp';
  fs.writeFileSync(tmp, JSON.stringify(obj, null, 2), 'utf8');
  fs.renameSync(tmp, p);
}

// ---------------------------------------------------------------- 安装向导（白屏引导页）
const SETUP_KEYS = ['cacheRoot', 'contentDir', 'stateDir', 'alistBase', 'sourceMount', 'cacheMount'];

function setupState() {
  const out = {
    configured: false, missing: [], errors: [], values: {}, alistUser: '',
    configPath: CONFIG_PATH, credPath: CRED_PATH,
  };
  let cfg = null; let cred = null;
  if (!fs.existsSync(CONFIG_PATH)) out.missing.push('cache-config.json');
  else {
    try { cfg = loadConfig(); }
    catch (e) { out.errors.push('cache-config.json 解析失败：' + e.message); }
  }
  if (cfg) {
    const miss = SETUP_KEYS.filter((k) => !cfg[k]);
    for (const k of miss) out.missing.push('cache-config.json:' + k);
    out.values = {
      cacheRoot: cfg.cacheRoot || '', contentDir: cfg.contentDir || '', stateDir: cfg.stateDir || '',
      alistBase: cfg.alistBase || '', sourceMount: cfg.sourceMount || '', cacheMount: cfg.cacheMount || '',
      alistLog: cfg.alistLog || '',
    };
  }
  if (!fs.existsSync(CRED_PATH)) out.missing.push('alist.credentials.json');
  else {
    try { cred = JSON.parse(fs.readFileSync(CRED_PATH, 'utf8')); }
    catch (e) { out.errors.push('alist.credentials.json 解析失败：' + e.message); }
  }
  if (cred) {
    for (const k of ['BaseUrl', 'Username', 'Password']) {
      if (!cred[k]) out.missing.push('alist.credentials.json:' + k);
    }
    out.alistUser = String(cred.Username || '');
    if (!out.values.alistBase) out.values.alistBase = String(cred.BaseUrl || '');
  }
  out.configured = out.missing.length === 0 && out.errors.length === 0;
  return { out, cfg, cred };
}

function setupPublicState(st) {
  return {
    ok: true,
    configured: st.out.configured,
    missing: st.out.missing,
    errors: st.out.errors,
    values: st.out.values,
    alistUser: st.out.alistUser,
    platform: process.platform,
    node: process.version,
  };
}

function setupCredInput(body, cred) {
  const baseUrl = String((body && body.baseUrl) || '').trim().replace(/\/+$/, '');
  const username = String((body && body.username) || '').trim();
  let password = String((body && body.password) || '');
  if (!password && cred && cred.Password && String(cred.BaseUrl || '').trim().replace(/\/+$/, '') === baseUrl && String(cred.Username || '') === username) {
    password = String(cred.Password);
  }
  if (!baseUrl) throw new Error('请填写 AList 地址');
  if (!/^https?:\/\//i.test(baseUrl)) throw new Error('AList 地址要以 http:// 或 https:// 开头');
  if (!username) throw new Error('请填写 AList 用户名');
  if (!password) throw new Error('请填写 AList 密码');
  return { baseUrl, username, password };
}

async function fetchSetup(url, opts = {}, timeoutMs = 12000) {
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), timeoutMs);
  try { return await fetch(url, { ...opts, signal: ctrl.signal }); }
  catch (e) {
    if (e && e.name === 'AbortError') throw new Error('请求超时（' + Math.round(timeoutMs / 1000) + ' 秒）');
    throw new Error(String((e && e.message) || e));
  } finally { clearTimeout(timer); }
}

async function setupAlistLogin(baseUrl, username, password) {
  let r;
  try {
    r = await fetchSetup(baseUrl + '/api/auth/login', {
      method: 'POST', headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ username, password }),
    });
  } catch (e) { throw new Error('连不上 AList（' + baseUrl + '）：' + e.message + '。请确认 AList 已启动、地址端口正确。'); }
  let j; try { j = await r.json(); } catch { throw new Error('AList 返回的不是 JSON（HTTP ' + r.status + '）'); }
  if (!j || j.code !== 200 || !j.data || !j.data.token) {
    throw new Error('AList 登录失败：' + ((j && j.message) || ('HTTP ' + r.status)) + '（确认账号是 AList 管理员且密码正确）');
  }
  const token = j.data.token;
  let storages = [];
  try {
    const sr = await fetchSetup(baseUrl + '/api/admin/storage/list', { headers: { authorization: token } }, 12000);
    const sj = await sr.json();
    if (sj && sj.code === 200 && sj.data && Array.isArray(sj.data.content)) storages = sj.data.content;
  } catch { /* 列表失败不阻塞登录 */ }
  return { token, storages };
}

function setupStorageSummary(s) {
  let rootFolder = '';
  if (s.driver === 'Local') {
    try {
      const a = typeof s.addition === 'string' ? JSON.parse(s.addition) : (s.addition || {});
      rootFolder = String(a.root_folder_path || '');
    } catch { /* ignore */ }
  }
  return {
    id: s.id,
    mount_path: String(s.mount_path || ''),
    driver: String(s.driver || ''),
    status: String(s.status || '').split('\n')[0],
    disabled: !!s.disabled,
    root_folder_path: rootFolder,
  };
}

function log(...args) {
  const line = `[${new Date().toISOString()}] ${args.join(' ')}`;
  try {
    fs.appendFileSync(path.join(loadConfig().stateDir, 'web.log'), line + '\n', 'utf8');
  } catch { /* 日志失败不影响服务 */ }
}

function hashOf(vpath) {
  return crypto.createHash('md5').update(vpath, 'utf8').digest('hex');
}

function stateFile(cfg, name) {
  return path.join(cfg.stateDir, name);
}

// 某一集已经下到第几字节（各块 .done 之和）
function downloadedBytes(cfg, vpath) {
  const h = hashOf(vpath);
  const dir = path.join(cfg.stateDir, 'dl');
  let total = 0;
  try {
    for (const f of fs.readdirSync(dir)) {
      if (f.startsWith(h + '.b') && f.endsWith('.done')) {
        const v = Number.parseInt(fs.readFileSync(path.join(dir, f), 'utf8').trim(), 10);
        if (Number.isFinite(v)) total += v;
      }
    }
  } catch { /* 目录不存在 = 0 */ }
  return total;
}

// 速度靠两次采样差分，前端 5 秒轮询正好
// 速度用 5 秒滑动窗口算，而不是「和上一次采样的差」。
// 原因：worker 每 1 秒才刷一次进度文件，页面 1 秒轮询时两次采样常落在同一窗口里，
// 差值 0 会把速度误判成 0（看起来就是「下载中但速度 0」）。
const speedSamples = new Map();
const SPEED_WINDOW_MS = 5000;
function speedOf(vpath, bytes) {
  const now = Date.now();
  const arr = speedSamples.get(vpath) || [];
  arr.push({ t: now, bytes });
  while (arr.length > 2 && now - arr[0].t > SPEED_WINDOW_MS) arr.shift();
  speedSamples.set(vpath, arr);
  if (arr.length < 2) return null;
  const first = arr[0];
  const dt = (now - first.t) / 1000;
  if (dt < 0.8) return null;
  const bps = (bytes - first.bytes) / dt;
  return bps > 0 ? Math.round(bps) : 0;
}

function sourceOf(catalogEntry, watchlist) {
  if (watchlist.has(catalogEntry.vpath)) return 'watchlist';
  return catalogEntry.source || 'play';
}

// 把 /media/x 映射成本地缓存路径，并做越界检查。
// 每段按 ConvertTo-WinSafeSegment 同规则清洗（尾点/空格/非法字符/保留设备名），
// 与 engine/cache-lib.ps1 的 ConvertTo-SafeLocalPath 保持一致：
// 历史遗留的尾点目录（如 MOVIE.2024.\）在 Win32 普通 API 下解析不到，必须先清洗。
function toLocalPath(cfg, vpath) {
  if (!vpath.startsWith(cfg.sourceMount + '/')) return null;
  // 多盘分流后，实际落盘位置以 catalog 记录为准（可能在 E 盘的链接目录下）
  try {
    const cat0 = readJson(stateFile(cfg, 'catalog.json'), { files: {} });
    const rec = cat0.files && cat0.files[vpath];
    if (rec && typeof rec.localPath === 'string' && rec.localPath) return safeLocalPath(rec.localPath);
  } catch { /* 回落到按规则计算 */ }
  const rel = vpath.slice(cfg.sourceMount.length + 1);
  const root = path.resolve(cfg.contentDir);
  let full = path.resolve(root, rel);
  if (full !== root && !full.startsWith(root + path.sep)) return null;
  full = safeLocalPath(full);
  const suffix = typeof cfg.localNameSuffix === 'string' ? cfg.localNameSuffix : '';
  if (suffix && full !== root) {
    const d = path.dirname(full);
    const nm = path.basename(full, path.extname(full));
    full = path.join(d, winSafeSegment(nm + suffix + path.extname(full)));
  }
  return full;
}

// catalog 里记录的原始 localPath（未清洗）。daemon 还没跑 Repair-CatalogLocalPaths 时，
// 遗留文件仍可能在这个带尾点/不安全段的路径下。
function rawCatalogLocalPath(cfg, vpath) {
  try {
    const rec = (readJson(stateFile(cfg, 'catalog.json'), { files: {} }).files || {})[vpath];
    if (rec && typeof rec.localPath === 'string' && rec.localPath) return rec.localPath;
  } catch { /* ignore */ }
  return '';
}

// 规范路径 + 升级窗口期可能还在的旧路径，返回磁盘上实际存在的那个（没有则 actual=''）
function resolveExistingVideo(cfg, vpath, local) {
  const cands = [];
  if (local) cands.push(local);
  const raw = rawCatalogLocalPath(cfg, vpath);
  if (raw && !cands.includes(raw)) cands.push(raw);
  for (const c of cands) {
    try { if (fs.statSync(toLongPath(c)).isFile()) return { local, actual: c, candidates: cands }; } catch { /* 不存在 */ }
  }
  return { local, actual: '', candidates: cands };
}

function fileSize(p) {
  try { return fs.statSync(toLongPath(p)).size; } catch { return null; }
}

// ---------------------------------------------------------------- AList

let alistToken = null;
let alistTokenAt = 0;

async function getToken(cfg) {
  if (alistToken && Date.now() - alistTokenAt < 10 * 60 * 1000) return alistToken;
  const cred = JSON.parse(fs.readFileSync(CRED_PATH, 'utf8'));
  const r = await fetch(cfg.alistBase + '/api/auth/login', {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ username: cred.Username, password: cred.Password }),
  });
  const j = await r.json();
  if (j.code !== 200 || !j.data || !j.data.token) throw new Error('AList 登录失败');
  alistToken = j.data.token;
  alistTokenAt = Date.now();
  return alistToken;
}

// ------------------------------------------------------ 总大小补录
// catalog 里 size=0 的任务（历史上创建时没探测到），用它旁边目录信息补齐。
// 只写独立的 sizes.json，绝不碰 catalog.json（那是 cache-sync 的地盘）。
const SIZE_CACHE_PATH = () => stateFile(loadConfig(), 'sizes.json');
let sizeCache = {};
let sizeCacheLoaded = false;
const sizeProbing = new Set();

function loadSizeCache() {
  if (sizeCacheLoaded) return sizeCache;
  sizeCache = readJson(SIZE_CACHE_PATH(), {}) || {};
  sizeCacheLoaded = true;
  return sizeCache;
}

function sizeOf(vpath) {
  const c = loadSizeCache();
  return Number(c[vpath]) || 0;
}

async function probeSize(vpath) {
  if (sizeProbing.has(vpath)) return;
  sizeProbing.add(vpath);
  try {
    const cfg = loadConfig();
    const dir = vpath.slice(0, vpath.lastIndexOf('/'));
    const base = vpath.slice(vpath.lastIndexOf('/') + 1);
    const list = await alistList(cfg, dir, false);
    const hit = (list || []).find((x) => x.name === base);
    if (hit && Number(hit.size) > 0) {
      const c = loadSizeCache();
      c[vpath] = Number(hit.size);
      writeJson(SIZE_CACHE_PATH(), c);
      log('补录总大小 ' + (Number(hit.size) / 1073741824).toFixed(2) + ' GB: ' + base);
    }
  } catch { /* 网络问题下轮再试 */ } finally {
    sizeProbing.delete(vpath);
  }
}

async function alistList(cfg, p, refresh = false) {
  const tok = await getToken(cfg);
  const r = await fetch(cfg.alistBase + '/api/fs/list', {
    method: 'POST',
    headers: { 'content-type': 'application/json', authorization: tok },
    body: JSON.stringify({ path: p, password: '', page: 1, per_page: 0, refresh: !!refresh }),
  });
  const j = await r.json();
  if (j.code !== 200 || !j.data) throw new Error(j.message || '读取目录失败');
  return j.data.content || [];
}

async function alistSearch(cfg, parent, keywords) {
  const tok = await getToken(cfg);
  const r = await fetch(cfg.alistBase + '/api/fs/search', {
    method: 'POST',
    headers: { 'content-type': 'application/json', authorization: tok },
    body: JSON.stringify({ parent, keywords, scope: 0, page: 1, per_page: 200, password: '' }),
  });
  const j = await r.json();
  if (j.code !== 200 || !j.data) throw new Error(j.message || '搜索失败');
  return j.data.content || [];
}

// ---------------------------------------------------------------- 本地影片索引
// AList 的 /api/fs/search 需要它自己建索引，默认没开（返回 search not available）。
// 所以这里自己递归扫一遍 /media，把片名缓存下来，搜索就变成内存过滤了。

const indexStatus = { building: false, dirs: 0, found: 0, startedAt: null, error: null };
let indexBuiltAt = 0;
let lastIndexAttemptAt = 0;

function indexPath() {
  return path.join(loadConfig().stateDir, 'search-index.json');
}

function readIndex() {
  return readJson(indexPath(), null);
}

function indexIsUsable(idx) {
  return !!(idx && idx.builtAt && Array.isArray(idx.entries) && idx.entries.length > 0);
}

function indexIsStale(idx, maxAgeMs) {
  if (!indexIsUsable(idx)) return true;
  const builtAtL = Date.parse(idx.builtAt) || 0;
  return !builtAtL || (Date.now() - builtAtL) > maxAgeMs;
}

// 索引为空/构建失败后不要等 6 小时才重试；但失败时加 30 秒冷却，避免每个请求都打爆 AList。
function maybeBuildIndex(maxAgeMs) {
  if (indexStatus.building) return false;
  if (!indexIsStale(readIndex(), maxAgeMs)) return false;
  if (Date.now() - lastIndexAttemptAt < 30 * 1000) return false;
  buildIndex();
  return true;
}

async function buildIndex() {
  if (indexStatus.building) return;
  const cfg = loadConfig();
  indexStatus.building = true;
  indexStatus.dirs = 0;
  indexStatus.found = 0;
  indexStatus.startedAt = new Date().toISOString();
  indexStatus.error = null;
  lastIndexAttemptAt = Date.now();
  log('开始建立影片索引');
  try {
    const entries = [];
    const queue = [cfg.sourceMount];
    const seen = new Set(queue);
    const deadline = Date.now() + 10 * 60 * 1000;
    let failedDirs = 0;
    let lastErr = '';
    while (queue.length > 0 && Date.now() < deadline && entries.length < 50000) {
      const dir = queue.shift();
      let list = [];
      try {
        list = await alistList(cfg, dir);
      } catch (e) {
        failedDirs += 1;
        lastErr = String((e && e.message) || e);
        continue;
      }
      indexStatus.dirs += 1;
      for (const e of list) {
        const vp = dir.replace(/\/+$/, '') + '/' + e.name;
        if (e.is_dir) {
          if (!seen.has(vp)) { seen.add(vp); queue.push(vp); }
          // 目录也进索引，这样全库搜索能按文件夹名找片
          entries.push({ name: e.name, vpath: vp, size: 0, modified: e.modified || null, isDir: true });
        } else if (videoExtsOf(cfg).includes(path.extname(e.name).toLowerCase())) {
          entries.push({ name: e.name, vpath: vp, size: Number(e.size) || 0, modified: e.modified || null, isDir: false });
          indexStatus.found += 1;
        }
      }
    }
    if (indexStatus.dirs === 0) {
      // AList 未就绪 / 挂载未授权时最常见的坑：绝不再写一份空索引并当 6 小时有效。
      indexStatus.error = lastErr ? ('没有扫描到任何目录：' + lastErr) : '没有扫描到任何目录（请检查 AList 与源挂载）';
      log('影片索引失败: ' + indexStatus.error);
      return;
    }
    if (entries.length === 0) {
      indexStatus.error = '源目录扫描完成但没有任何条目（请检查挂载与授权）';
      log('影片索引失败: ' + indexStatus.error);
      return;
    }
    writeJson(indexPath(), { builtAt: new Date().toISOString(), entries });
    indexBuiltAt = Date.now();
    const videos = entries.filter((e) => !e.isDir).length;
    log(`影片索引完成: ${videos} 个影片，扫描 ${indexStatus.dirs} 个目录` + (failedDirs ? `（${failedDirs} 个目录读取失败）` : ''));
  } catch (err) {
    indexStatus.error = String(err && err.message || err);
    log('影片索引失败: ' + indexStatus.error);
  } finally {
    indexStatus.building = false;
  }
}


// ---------------------------------------------------------------- 状态汇总

const subProbeCache = new Map();

let disksCache = { at: 0, data: [] };

function statfsAt(p) {
  if (!p) return null;
  try {
    const s = fs.statfsSync(p);
    const total = Number(s.blocks) * Number(s.bsize);
    const free = Number(s.bavail) * Number(s.bsize);
    if (total > 0 && Number.isFinite(total)) return { total, free };
  } catch { /* 服务账户对盘根可能没权限，继续试下一个候选路径 */ }
  return null;
}

// 优先 statfs 真实可写目录（LocalService 等服务账户直接 statfs("E:\\") 可能失败并误报 0）
function spaceForPath(p, drive) {
  const cands = [];
  if (p) cands.push(p);
  const d = String(drive || '').replace(/:$/, '');
  if (d) cands.push(d + ':\\');
  for (const c of cands) {
    const r = statfsAt(c);
    if (r) return r;
  }
  return { total: 0, free: 0 };
}

// 每个缓存根所在盘的总量 / 可用 / 本盘缓存占用（跳过 junction，避免重复统计）
function diskStats(cfg) {
  if (Date.now() - disksCache.at < 10000) return disksCache.data;
  const roots = (Array.isArray(cfg.contentRoots) && cfg.contentRoots.length)
    ? cfg.contentRoots
    : [{ path: cfg.contentDir, drive: '', label: '缓存' }];
  const out = [];
  for (const r of roots) {
    const p = String(r.path || '');
    const label = String(r.label || r.drive || '');
    const drv = String(r.drive || ((/([A-Za-z]):/.exec(p) || [])[1] || '')).toUpperCase();
    const sp = spaceForPath(p, drv);
    const total = sp.total;
    const free = sp.free;
    let used = 0; let count = 0;
    (function walk(d0) {
      let ents = [];
      try { ents = fs.readdirSync(d0, { withFileTypes: true }); } catch { return; }
      for (const e of ents) {
        const fp = path.join(d0, e.name);
        try {
          const lst = fs.lstatSync(fp);
          if (lst.isSymbolicLink()) continue;
          if (lst.isDirectory()) { walk(fp); continue; }
          used += lst.size; count += 1;
        } catch { /* 单个文件读不到就跳过 */ }
      }
    })(p);
    out.push({
      label, drive: drv,
      totalGB: Math.round((total / 1073741824) * 10) / 10,
      freeGB: Math.round((free / 1073741824) * 10) / 10,
      usedGB: Math.round((used / 1073741824) * 10) / 10,
      count,
    });
  }
  disksCache = { at: Date.now(), data: out };
  return out;
}
// 与 cache-lib 的 Select-CacheRoot 保持同一规则：可用空间最大的根
function predictRoot(cfg) {
  const roots = (Array.isArray(cfg.contentRoots) && cfg.contentRoots.length)
    ? cfg.contentRoots
    : [{ path: cfg.contentDir, drive: '', label: '缓存' }];
  let best = null; let bestRatio = -1;
  for (const r of roots) {
    const drv = String(r.drive || ((/([A-Za-z]):/.exec(String(r.path || '')) || [])[1] || '')).toUpperCase();
    const sp = spaceForPath(String(r.path || ''), drv);
    const free = sp.free;
    const total = sp.total;
    const ratio = total > 0 ? (free / total) : 0;
    if (ratio > bestRatio) { bestRatio = ratio; best = r; }
  }
  return best ? String(best.label || best.drive || '') : '';
}
function rootLabelOf(cfg, localPath) {
  try {
    const roots = Array.isArray(cfg.contentRoots) ? cfg.contentRoots : [];
    let best = null;
    let bestLen = -1;
    const lp = String(localPath || '');
    for (const r of roots) {
      const p = String(r.path || '');
      if (!p || !lp) continue;
      if (!lp.toLowerCase().startsWith(p.toLowerCase())) continue;
      if (p.length <= bestLen) continue;
      bestLen = p.length;
      best = r;
    }
    if (best) return String(best.label || best.drive || '');
    const m = /^([A-Za-z]):/.exec(lp);
    return m ? (m[1].toUpperCase() + '盘') : '';
  } catch { return ''; }
}
function buildState() {
  const cfg = loadConfig();
  const catalogRaw = readJson(stateFile(cfg, 'catalog.json'), { files: {} });
  const catalog = catalogRaw.files || {};
  const watchRaw = readJson(stateFile(cfg, 'watchlist.json'), { items: [] });
  const watchItems = Array.isArray(watchRaw.items) ? watchRaw.items : [];
  const watchSet = new Set(watchItems.map((w) => w.vpath));

  const isVideo = (n) => videoExtsOf(cfg).includes(path.extname(n).toLowerCase());
  const tasks = [];
  let cachedBytes = 0;
  let cachedCount = 0;
  let downloading = 0;
  let pending = 0;

  for (const [vpath, e] of Object.entries(catalog)) {
    if (!isVideo(vpath)) continue;
    const name = path.basename(vpath);
    const localPath = toLocalPath(cfg, vpath) || '';
    // 实际磁盘路径：daemon 还没迁移的旧尾点条目，文件可能仍在 catalog 原始 localPath 下
    let actualLocal = localPath;
    let total = Number(e.size) || 0;
    if (!total && e.state !== 'done') {
      total = sizeOf(vpath);
      if (!total) { probeSize(vpath); }
    }
    let have = 0;
    let exists = false;

    if (e.state === 'done') {
      let sz = fileSize(localPath);
      if (sz === null && typeof e.localPath === 'string' && e.localPath && e.localPath !== localPath) {
        const rawSz = fileSize(e.localPath);
        if (rawSz !== null) { sz = rawSz; actualLocal = e.localPath; }
      }
      if (sz !== null) {
        exists = true;
        have = sz;
        cachedBytes += sz;
        cachedCount += 1;
      }
    } else {
      have = downloadedBytes(cfg, vpath);
      // 有实际写入就说明在下载，不管 catalog 里状态是否已刷新
      // （编排进程偶尔来不及把 pending 改成 downloading，会导致页面漏显示）
      if (e.state === 'paused') { /* 保持 paused */ }
      else if (have > 0 || e.state === 'downloading') downloading += 1;
      if (e.state === 'pending') pending += 1;
    }

    const pct = total > 0 ? Math.min(100, (have / total) * 100) : 0;
    // 有效状态：有实际写入即视为下载中（catalog 的 state 可能还没刷新）
    const effState = exists ? 'done' : ((e.state === 'pending' && have > 0) ? 'downloading' : e.state);
    let speed = null;
    if (effState === 'downloading') speed = speedOf(vpath, have);

    const lastPlayed = e.lastPlayed ? new Date(e.lastPlayed) : (e.completedAt ? new Date(e.completedAt) : null);
    const daysLeft = lastPlayed
      ? Math.max(0, Number(cfg.retentionDays) - (Date.now() - lastPlayed.getTime()) / 86400000)
      : null;

    tasks.push({
      vpath,
      name,
      // 有实际写入就是下载中，避免编排没来得及刷新 state 时页面漏显示
      state: effState,
      source: sourceOf(e, watchSet),
      size: total,
      have,
      percent: Math.round(pct * 10) / 10,
      speed,
      exists,
      // 可直接拼到 AList 上的播放路径：必须用实体文件名（带【本地】后缀），
      // 否则 vpath 少了后缀会 404 object not found。
      playPath: (() => {
        try {
          if (!actualLocal) return '';
          const rel = path.relative(cfg.contentDir, actualLocal).split(path.sep).join('/');
          if (!rel || rel.startsWith('..')) return '';
          return String(cfg.cacheMount).replace(/\/+$/, '') + '/' + rel;
        } catch { return ''; }
      })(),
      rootLabel: rootLabelOf(cfg, actualLocal),
      hasSub: exists ? (() => {
        try {
          const d = path.dirname(actualLocal);
          const b = path.basename(actualLocal).replace(/\.[^.]+$/, '');
          const exts = ['.ass', '.srt', '.ssa', '.sup', '.idx', '.sub'];
          return fs.readdirSync(toLongPath(d)).some((f) => exts.includes(path.extname(f).toLowerCase()) && f.startsWith(b));
        } catch { return false; }
      })() : false,
      priority: Number(e.priority) || 0,
      lastError: e.lastError || '',
      failCount: Number(e.failCount) || 0,
      nextAttemptAt: e.nextAttemptAt || null,
      connections: Number(cfg.maxConcurrentDownloads) || 4,
      // active=真的在传数据。state 是上一轮留下的，两轮之间有几十秒空档，
      // 光看 state 会以为一直在下。
      active: effState === 'downloading' && speed !== null && speed > 0,
      failCount: Number(e.failCount) || 0,
      nextAttemptAt: e.nextAttemptAt || null,
      lastPlayed: e.lastPlayed || null,
      played: !!e.lastPlayed,
      daysLeft: daysLeft === null ? null : Math.round(daysLeft * 10) / 10,
    });
  }

  // 给「还没开始」的任务一个明确原因，页面上直接显示。
  // 用户的原话：排队可以，但我要知道为什么还在排队。
  {
    const maxT = Math.max(1, Number(cfg.maxConcurrentTasks) || 1);
    const waiting = tasks.filter((t) => t.state === 'pending');
    // 优先级高的排前面；同优先级按加入顺序
    waiting.sort((a, b) => (Number(b.priority) || 0) - (Number(a.priority) || 0));
    waiting.forEach((t, i) => {
      t.queuePos = i + 1;
      const at = t.nextAttemptAt ? new Date(t.nextAttemptAt).getTime() : 0;
      if (t.lastError && t.failCount > 0 && at > Date.now()) {
        const mins = Math.max(1, Math.ceil((at - Date.now()) / 60000));
        t.waitReason = '上次失败：' + t.lastError + '，约 ' + mins + ' 分钟后自动重试';
        t.waitCode = 'backoff';
      } else if (downloading >= maxT) {
        t.waitReason = '等待空位：正在下 ' + downloading + '/' + maxT + ' 部，空出来就轮到它';
        t.waitCode = 'slots';
      } else {
        t.waitReason = '马上开始（调度器约 10 秒一轮）';
        t.waitCode = 'soon';
      }
    });
    for (const t of tasks) {
      if (t.state === 'failed') {
        const at = t.nextAttemptAt ? new Date(t.nextAttemptAt).getTime() : 0;
        const mins = at > Date.now() ? Math.max(1, Math.ceil((at - Date.now()) / 60000)) : 0;
        t.waitReason = '上次失败' + (t.lastError ? '：' + t.lastError : '') + (mins ? '，约 ' + mins + ' 分钟后重试' : '');
        t.waitCode = 'failed';
      } else if (t.state === 'paused') {
        t.waitReason = '已暂停（点「继续」或「立即下载」恢复）';
        t.waitCode = 'paused';
      } else if (t.state === 'downloading' && t.have > 0 && t.speed === 0) {
        t.waitReason = '本轮刚结束，正在等下一轮（调度器约 10 秒）';
        t.waitCode = 'gap';
      }
    }
  }

  // 按状态和优先级排：下载中 > 排队 > 已完成
  const rank = { downloading: 0, pending: 1, failed: 2, done: 3 };
  tasks.sort((a, b) => {
    const ra = rank[a.state] ?? 4;
    const rb = rank[b.state] ?? 4;
    if (ra !== rb) return ra - rb;
    return String(b.lastPlayed || '').localeCompare(String(a.lastPlayed || ''));
  });

  const sp = spaceForPath(cfg.contentDir, '');
  const free = sp.free;
  const totalDisk = sp.total;

  return {
    now: new Date().toISOString(),
    host: HOST,
    port: PORT,
    config: {
      sourceMount: cfg.sourceMount,
      cacheMount: cfg.cacheMount,
      maxCacheGB: cfg.maxCacheGB,
      retentionDays: cfg.retentionDays,
      seriesAhead: cfg.seriesAhead,
      minSpeedMbps: cfg.minSpeedMbps,
      backoffMinutes: cfg.backoffMinutes,
      maxTotalMbps: cfg.maxTotalMbps,
      maxConcurrentTasks: cfg.maxConcurrentTasks,
      maxConcurrentDownloads: cfg.maxConcurrentDownloads,
      runSecondsPerCycle: cfg.runSecondsPerCycle,
    },
    disk: { free, total: totalDisk },
    disks: diskStats(cfg),
    counts: { cachedCount, cachedBytes, downloading, pending, total: tasks.length },
    tasks,
    watchlist: watchItems.map((w) => {
      const ce = catalog[w.vpath] || null;
      const lp = ce ? String(ce.localPath || '') : '';
      const lb = lp ? rootLabelOf(cfg, lp) : '';
      return {
        vpath: w.vpath,
        name: path.basename(w.vpath),
        addedAt: w.addedAt,
        state: (ce || {}).state || 'pending',
        rootLabel: lb || predictRoot(cfg),
        rootLabelPredicted: !lb,
      };
    }),
  };
}

// ---------------------------------------------------------------- 写操作

function addToWatchlist(paths) {
  const cfg = loadConfig();
  const p = stateFile(cfg, 'watchlist.json');
  const cur = readJson(p, { items: [] });
  const items = Array.isArray(cur.items) ? cur.items : [];
  const have = new Set(items.map((x) => x.vpath));
  let added = 0;
  for (const raw of paths) {
    const vp = String(raw || '').trim().replace(/\/+$/, '');
    if (!vp.startsWith(cfg.sourceMount + '/')) continue;
    if (have.has(vp)) continue;
    items.push({ vpath: vp, addedAt: new Date().toISOString() });
    have.add(vp);
    added += 1;
  }
  writeJson(p, { items });
  log(`片单新增 ${added} 条`);
  return added;
}

function removeFromWatchlist(vpath) {
  const cfg = loadConfig();
  const p = stateFile(cfg, 'watchlist.json');
  const cur = readJson(p, { items: [] });
  const items = (Array.isArray(cur.items) ? cur.items : []).filter((x) => x.vpath !== vpath);
  writeJson(p, { items });
  log(`片单移除 ${vpath}`);
  return true;
}

// 删除视频同目录同基名的外挂字幕（命名对应 cache-sync.ps1 的 Save-Sidecars：
// 视频名去扩展名 + "." 开头 + 字幕扩展名），避免字幕残留导致目录删不掉。
// 走 \\?\ 扩展前缀：历史遗留的尾点目录（MOVIE.2024.\）只有扩展路径才能访问
function removeVideoSidecars(videoLocal) {
  if (!videoLocal) return 0;
  const exts = ['.ass', '.srt', '.ssa', '.sup', '.idx', '.sub'];
  let removed = 0;
  try {
    const dir = path.dirname(videoLocal);
    const stem = path.basename(videoLocal, path.extname(videoLocal)).toLowerCase() + '.';
    for (const name of fs.readdirSync(toLongPath(dir))) {
      if (!name.toLowerCase().startsWith(stem)) continue;
      if (!exts.includes(path.extname(name).toLowerCase())) continue;
      try { fs.unlinkSync(toLongPath(path.join(dir, name))); removed += 1; } catch { /* ignore */ }
    }
  } catch { /* 目录可能不存在 */ }
  return removed;
}

// 自底向上删空目录（长路径安全、跳过 junction/符号链接），到 contentDir 为止
function pruneEmptyDirs(root, start) {
  const rootAbs = path.resolve(root);
  let d = path.resolve(start);
  while (d !== rootAbs && d.startsWith(rootAbs + path.sep)) {
    try {
      const st = fs.lstatSync(toLongPath(d));
      if (st.isSymbolicLink() || !st.isDirectory()) break;   // 链接不能当空目录删
    } catch { break; }
    let names;
    try { names = fs.readdirSync(toLongPath(d)); } catch { break; }
    if (names.length !== 0) break;
    try { fs.rmdirSync(toLongPath(d)); } catch { break; }
    d = path.dirname(d);
  }
}

function deleteCached(vpath) {
  const cfg = loadConfig();
  const local = toLocalPath(cfg, vpath);
  if (!local) throw new Error('非法路径');
  // 候选路径：清洗后的规范路径 + catalog 里未清洗的原始路径（daemon 还没迁移的旧尾点条目）
  const resolved = resolveExistingVideo(cfg, vpath, local);
  const candidates = resolved.candidates;
  const hadFile = !!resolved.actual;
  if (hadFile) fs.unlinkSync(toLongPath(resolved.actual));
  for (const c of candidates) removeVideoSidecars(c);

  // 文件和 catalog 里都没有 -> 什么都不做，别写脏墓碑、别清目录
  const cp0 = stateFile(cfg, 'catalog.json');
  const cat0 = readJson(cp0, { files: {} });
  const inCatalog = !!(cat0.files && cat0.files[vpath]);
  if (!hadFile && !inCatalog) return false;

  // 写墓碑：否则同一 vpath 之后被片单/追剧预取再次入队时会被重新下载
  try {
    const tp = stateFile(cfg, 'cancelled.json');
    const tb = readJson(tp, { items: [] });
    const items = Array.isArray(tb.items) ? tb.items : [];
    if (!items.some((x) => x && x.vpath === vpath)) {
      items.push({ vpath, at: new Date().toISOString() });
      writeJson(tp, { items: items.slice(-200) });
    }
  } catch (e) { log('写墓碑失败: ' + e.message); }

  // 清理空的父目录，避免 /cache 里留下同名空文件夹（新旧两条候选路径都清）
  try {
    const root = path.resolve(cfg.contentDir);
    for (const c of candidates) pruneEmptyDirs(root, path.dirname(c));
  } catch (e) { log('清理空目录失败: ' + e.message); }

  // 顺手从 catalog 和片单里摘掉
  const cp = stateFile(cfg, 'catalog.json');
  const cat = readJson(cp, { files: {} });
  if (cat.files && cat.files[vpath]) {
    delete cat.files[vpath];
    writeJson(cp, cat);
  }
  const wp = stateFile(cfg, 'watchlist.json');
  const w = readJson(wp, { items: [] });
  writeJson(wp, { items: (Array.isArray(w.items) ? w.items : []).filter((x) => x.vpath !== vpath) });
  log(`删除缓存 ${vpath}`);
  return true;
}

function cancelTask(vpath) {
  const cfg = loadConfig();
  const h = hashOf(vpath);
  // 删半成品
  try {
    const part = path.join(cfg.cacheRoot, 'parts', h + '.part');
    if (fs.existsSync(part)) fs.unlinkSync(part);
  } catch { /* 忽略 */ }
  // 删分块进度
  try {
    const dl = path.join(cfg.stateDir, 'dl');
    for (const f of fs.readdirSync(dl)) {
      if (f.startsWith(h + '.')) fs.unlinkSync(path.join(dl, f));
    }
  } catch { /* 忽略 */ }
  // 从 catalog 和片单摘除
  const cp = stateFile(cfg, 'catalog.json');
  const cat = readJson(cp, { files: {} });
  if (cat.files && cat.files[vpath]) {
    delete cat.files[vpath];
    writeJson(cp, cat);
  }
  const wp = stateFile(cfg, 'watchlist.json');
  const w = readJson(wp, { items: [] });
  writeJson(wp, { items: (Array.isArray(w.items) ? w.items : []).filter((x) => x.vpath !== vpath) });
  // 取消墓碑：sync 每轮会把内存里的 catalog 整份写回，不留标记的话条目会被复活；
  // 日志里那条播放记录下次被扫到也会重新入队。墓碑就是这两个坑的封条。
  const tp = stateFile(cfg, 'cancelled.json');
  const tb = readJson(tp, { items: [] });
  const others = (Array.isArray(tb.items) ? tb.items : []).filter((x) => x.vpath !== vpath);
  others.push({ vpath, at: new Date().toISOString() });
  writeJson(tp, { items: others });
  log('取消任务 ' + vpath);
}

function setTaskState(vpath, action) {
  const cfg = loadConfig();
  const cp = stateFile(cfg, 'catalog.json');
  const cat = readJson(cp, { files: {} });
  const e = cat.files && cat.files[vpath];
  if (!e) throw new Error('任务不存在');
  if (action === 'pause') {
    e.state = 'paused';
    // 推远一点，PS 那边的时间比较就不会放它进来
    e.nextAttemptAt = new Date(Date.now() + 365 * 86400000).toISOString();
    e.lastError = '手动暂停';
  } else if (action === 'resume') {
    if (e.state === 'paused') e.state = 'pending';
    e.nextAttemptAt = null;
    e.failCount = 0;
    e.lastError = null;
  } else {
    throw new Error('未知操作: ' + action);
  }
  writeJson(cp, cat);
  log(`任务 ${action}: ${vpath}`);
}

// 优先级：高 20 / 普通 10 / 低 0
const PRIORITY_LEVELS = { high: 20, normal: 10, low: 0 };

function setTaskPriority(vpath, level) {
  const v = PRIORITY_LEVELS[String(level)];
  if (v === undefined) throw new Error('未知优先级: ' + level);
  const cfg = loadConfig();
  const cp = stateFile(cfg, 'catalog.json');
  const cat = readJson(cp, { files: {} });
  const e = cat.files && cat.files[vpath];
  if (!e) throw new Error('任务不存在');
  e.priority = v;
  writeJson(cp, cat);
  log(`任务优先级 -> ${level}(${v}): ${vpath}`);
}

// 可在线调整的配置项
const EDITABLE_SETTINGS = [
  { key: 'maxTotalMbps', label: '总带宽上限(Mbps，0=不限)', type: 'number', min: 0, max: 10000, step: 1 },
  { key: 'maxConcurrentTasks', label: '同时下几部', type: 'number', min: 1, max: 6, step: 1 },
  { key: 'maxConcurrentDownloads', label: '每部几条连接', type: 'number', min: 1, max: 32, step: 1 },
  { key: 'seriesAhead', label: '追剧预取集数', type: 'number', min: 0, max: 10, step: 1 },
  { key: 'minSpeedMbps', label: '低速止损阈值(Mbps)', type: 'number', min: 1, max: 500, step: 1 },
  { key: 'backoffMinutes', label: '低速后等多久重试(分钟)', type: 'number', min: 1, max: 720, step: 1 },
  { key: 'maxCacheGB', label: '缓存容量上限(GB)', type: 'number', min: 10, max: 5000, step: 10 },
  { key: 'retentionDays', label: '保留天数', type: 'number', min: 1, max: 365, step: 1 },
  { key: 'minFreeGB', label: '磁盘低于此值暂停下载(GB)', type: 'number', min: 0, max: 500, step: 1 },
  { key: 'autoQueueOnPlay', label: '播过就自动缓存（关掉=先缓存后看）', type: 'bool' },
  { key: 'localNameSuffix', label: '本地副本文件名后缀', type: 'text' }];

function getSettings() {
  const cfg = loadConfig();
  const out = {};
  for (const s of EDITABLE_SETTINGS) {
    out[s.key] = cfg[s.key] === undefined ? null : cfg[s.key];
  }
  return { fields: EDITABLE_SETTINGS, values: out };
}

function saveSettings(patch) {
  const cfgPath = CONFIG_PATH;
  const cfg = loadConfig();
  const changed = [];
  for (const s of EDITABLE_SETTINGS) {
    if (!(s.key in patch)) continue;
    let v;
    if (s.type === 'bool') {
      const raw = patch[s.key];
      v = (raw === true || raw === 'true' || raw === 1 || raw === '1');
    } else if (s.type === 'text') {
      v = String(patch[s.key] == null ? '' : patch[s.key]);
      // 文件名后缀一旦置空，已有缓存的实际文件名就与计算路径对不上，全部会显示成“未下载”
      if (s.key === 'localNameSuffix' && v === '' && String(cfg[s.key] || '') !== '') {
        const catNow = readJson(stateFile(cfg, 'catalog.json'), { files: {} });
        const doneCount = Object.values(catNow.files || {}).filter((x) => x && x.state === 'done').length;
        if (doneCount > 0) throw new Error('已有 ' + doneCount + ' 个缓存文件带后缀，不能清空（会全部显示成未下载）');
      }
    } else {
      // 空字符串/空白/非数字一律跳过：Number('') 是 0，会把用户清空的输入静默改成最小值
      const rawNum = patch[s.key];
      if (rawNum === null || rawNum === undefined) continue;
      const txt = String(rawNum).trim();
      if (txt === '') continue;
      v = Number(txt);
      if (!Number.isFinite(v)) continue;
      v = Math.max(s.min, Math.min(s.max, Math.round(v)));
    }
    if (cfg[s.key] !== v) { cfg[s.key] = v; changed.push(`${s.key}=${v}`); }
  }
  if (changed.length) {
    const tmp = cfgPath + '.tmp';
    fs.writeFileSync(tmp, JSON.stringify(cfg, null, 2), 'utf8');
    fs.renameSync(tmp, cfgPath);
    log('设置变更: ' + changed.join(', '));
  }
  return changed;
}


function sendJson(res, code, obj) {
  const body = Buffer.from(JSON.stringify(obj), 'utf8');
  res.writeHead(code, {
    'content-type': 'application/json; charset=utf-8',
    'content-length': body.length,
    'cache-control': 'no-store',
  });
  res.end(body);
}

async function readBody(req) {
  const chunks = [];
  for await (const c of req) chunks.push(c);
  if (!chunks.length) return {};
  try { return JSON.parse(Buffer.concat(chunks).toString('utf8')); } catch { return {}; }
}

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, `http://${req.headers.host || 'localhost'}`);
  try {
    // 轻量模式：去掉 manifest 和 SW 注册，让 Chrome 退回「添加到主屏幕」
    if (req.method === 'GET' && url.pathname === '/lite') {
      try {
        let html = fs.readFileSync(path.join(__dirname, 'index.html'), 'utf8');
        html = html.replace(/<link rel="manifest"[^>]*>\s*/i, '');
        html = html.replace(/navigator\.serviceWorker\.register\([^)]*\)/g, 'void 0');
        const buf = Buffer.from(html, 'utf8');
        res.writeHead(200, { 'content-type': 'text/html; charset=utf-8', 'content-length': buf.length, 'cache-control': 'no-store' });
        res.end(buf);
      } catch {
        sendJson(res, 500, { ok: false, error: 'lite 模式渲染失败' });
      }
      return;
    }
    // PWA 静态资源（白名单，避免变成任意文件服务器）
    const STATIC = {
      '/manifest.webmanifest': ['application/manifest+json; charset=utf-8', 'manifest.webmanifest'],
      '/icon-192.png': ['image/png', 'icon-192.png'],
      '/icon-512.png': ['image/png', 'icon-512.png'],
      '/apple-touch-icon.png': ['image/png', 'apple-touch-icon.png'],
      '/favicon.ico': ['image/png', 'icon-192.png'],
      '/sw.js': ['application/javascript; charset=utf-8', 'sw.js'],
    };
    if (req.method === 'GET' && STATIC[url.pathname]) {
      const [ctype, fname] = STATIC[url.pathname];
      try {
        const buf = fs.readFileSync(path.join(__dirname, fname));
        res.writeHead(200, { 'content-type': ctype, 'content-length': buf.length, 'cache-control': 'public, max-age=86400' });
        res.end(buf);
      } catch {
        sendJson(res, 404, { ok: false, error: 'not found' });
      }
      return;
    }

    // ---- 白屏安装向导 API ----
    if (req.method === 'GET' && url.pathname === '/api/setup/status') {
      return sendJson(res, 200, setupPublicState(setupState()));
    }

    if (req.method === 'POST' && url.pathname === '/api/setup/test-alist') {
      const body = await readBody(req);
      try {
        const st = setupState();
        const credIn = setupCredInput(body, st.cred);
        const login = await setupAlistLogin(credIn.baseUrl, credIn.username, credIn.password);
        const storages = login.storages.map(setupStorageSummary).filter((s) => s.mount_path);
        let source = null;
        const src = String(body.sourceMount || '').trim();
        if (src) {
          if (!src.startsWith('/')) {
            source = { ok: false, error: '片源挂载路径要以 / 开头' };
          } else {
            try {
              const lr = await fetchSetup(credIn.baseUrl + '/api/fs/list', {
                method: 'POST', headers: { 'content-type': 'application/json', authorization: login.token },
                body: JSON.stringify({ path: src, password: '', page: 1, per_page: 20 }),
              }, 25000);
              const lj = await lr.json();
              if (lj && lj.code === 200 && lj.data) source = { ok: true, count: (lj.data.content || []).length };
              else {
                const msg = String((lj && lj.message) || ('HTTP ' + lr.status));
                let hint = '请确认该挂载已在 AList 中配置好并能列出文件';
                if (/need verify|verify/i.test(msg)) hint = '夸克TV 尚未完成授权：在 AList 管理页点该存储的“禁用→启用”完成扫码（不要点编辑页保存）';
                if (/设备数超限/.test(msg)) hint = '夸克TV 设备数超限：在手机夸克 App 登录设备管理解绑旧 TV 设备后重试';
                source = { ok: false, error: msg, hint };
              }
            } catch (e) { source = { ok: false, error: '读取片源目录失败：' + e.message }; }
          }
        }
        return sendJson(res, 200, { ok: true, baseUrl: credIn.baseUrl, storages, source });
      } catch (e) {
        return sendJson(res, 200, { ok: false, error: String((e && e.message) || e) });
      }
    }

    if (req.method === 'POST' && url.pathname === '/api/setup/apply') {
      const body = await readBody(req);
      try {
        const st = setupState();
        const credIn = setupCredInput(body, st.cred);
        const sourceMount = String(body.sourceMount || '').trim();
        const cacheMount = String(body.cacheMount || '').trim() || '/★本地缓存★';
        const cacheRootRaw = String(body.cacheRoot || '').trim();
        const createCacheMount = !!body.createCacheMount;
        if (!sourceMount.startsWith('/')) throw new Error('请选择片源挂载（以 / 开头）');
        if (!cacheMount.startsWith('/')) throw new Error('本地缓存挂载名要以 / 开头');
        if (!cacheRootRaw) throw new Error('请填写缓存目录');
        const cacheRoot = path.resolve(cacheRootRaw);
        const rootParsed = path.parse(cacheRoot);
        const rootOnly = rootParsed.root.replace(/[\\/]+$/, '').toLowerCase();
        if (cacheRoot.replace(/[\\/]+$/, '').toLowerCase() === rootOnly) throw new Error('缓存目录不能直接用磁盘根目录，请填如 D:\\MediaCache');
        const contentDir = path.join(cacheRoot, 'content');
        const stateDir = path.join(cacheRoot, 'state');
        const partsDir = path.join(cacheRoot, 'parts');
        for (const d of [cacheRoot, contentDir, stateDir, partsDir]) fs.mkdirSync(d, { recursive: true });
        try { fs.accessSync(cacheRoot, fs.constants.W_OK); fs.accessSync(stateDir, fs.constants.W_OK); }
        catch { throw new Error('缓存目录不可写：' + cacheRoot + '（换一个有写权限的目录）'); }

        const login = await setupAlistLogin(credIn.baseUrl, credIn.username, credIn.password);

        const lr = await fetchSetup(credIn.baseUrl + '/api/fs/list', {
          method: 'POST', headers: { 'content-type': 'application/json', authorization: login.token },
          body: JSON.stringify({ path: sourceMount, password: '', page: 1, per_page: 20 }),
        }, 25000);
        const lj = await lr.json();
        if (!lj || lj.code !== 200) {
          throw new Error('片源挂载 ' + sourceMount + ' 读取失败：' + String((lj && lj.message) || ('HTTP ' + lr.status)) + '。请确认 AList 已授权且能列出文件');
        }

        const normPath = (p) => String(p || '').replace(/[\\/]+$/, '').toLowerCase();
        let cacheSt = login.storages.find((s) => String(s.mount_path) === cacheMount);
        let createdCacheMount = false;
        if (cacheSt) {
          if (cacheSt.driver !== 'Local') throw new Error('AList 里的 ' + cacheMount + ' 已被 ' + cacheSt.driver + ' 驱动占用，请换个本地缓存挂载名（如 /local-cache）');
          const sum = setupStorageSummary(cacheSt);
          if (normPath(sum.root_folder_path) !== normPath(contentDir)) {
            throw new Error('AList 里的 ' + cacheMount + ' 指向的不是 ' + contentDir + '（当前：' + (sum.root_folder_path || '空') + '）。请修改该 Local 存储的根文件夹路径，或换个挂载名重试');
          }
        } else {
          if (!createCacheMount) {
            return sendJson(res, 200, { ok: false, needCacheMount: true, error: 'AList 里还没有本地缓存挂载 ' + cacheMount + '，请勾选“自动创建”后重试' });
          }
          const addJson = JSON.stringify({
            root_folder_path: contentDir, thumbnail: false, use_ffmpeg: false, thumb_cache_folder: '',
            thumb_concurrency: '16', thumb_pixel: '320', video_thumb_pos: '20%', show_hidden: false, mkdir_perm: '755',
          });
          const bodyC = JSON.stringify({
            mount_path: cacheMount, order: 0, remark: 'Reelcache local cache (auto setup)', cache_expiration: 30,
            web_proxy: false, webdav_policy: 'native_proxy', down_proxy_url: '', down_proxy_sign: true,
            extract_folder: 'front', enable_sign: false, driver: 'Local', order_by: 'name', order_direction: 'asc',
            addition: addJson, status: 'work',
          });
          const cr = await fetchSetup(credIn.baseUrl + '/api/admin/storage/create', {
            method: 'POST', headers: { 'content-type': 'application/json; charset=utf-8', authorization: login.token },
            body: Buffer.from(bodyC, 'utf8'),
          }, 20000);
          let cj = null; try { cj = await cr.json(); } catch { /* ignore */ }
          if (!cj || cj.code !== 200) throw new Error('自动创建本地缓存挂载失败：' + String((cj && cj.message) || ('HTTP ' + cr.status)) + '。可稍后在 AList 管理页手动添加 Local 存储指向 ' + contentDir);
          createdCacheMount = true;
        }

        const tplPath = path.join(__dirname, '..', 'examples', 'cache-config.example.json');
        const cfg = readJson(tplPath, null);
        if (!cfg) throw new Error('缺少模板 examples/cache-config.example.json，无法生成配置');
        const prev = st.cfg || {};
        cfg.cacheRoot = cacheRoot;
        cfg.contentDir = contentDir;
        cfg.stateDir = stateDir;
        cfg.alistBase = credIn.baseUrl;
        cfg.sourceMount = sourceMount;
        cfg.cacheMount = cacheMount;
        cfg.alistLog = prev.alistLog || '';
        const driveLetter = (path.parse(contentDir).root.match(/^([A-Za-z]):/) || [null, ''])[1].toUpperCase();
        cfg.contentRoots = [{ path: contentDir, drive: driveLetter, label: driveLetter ? (driveLetter + '盘') : '缓存', partsDir }];

        const stamp = new Date().toISOString().replace(/[-:T]/g, '').slice(0, 14);
        for (const f of [CONFIG_PATH, CRED_PATH]) {
          if (fs.existsSync(f)) { try { fs.copyFileSync(f, f + '.bak-' + stamp); } catch { /* 备份失败不阻塞 */ } }
        }
        const writeNoBom = (p, obj) => {
          fs.mkdirSync(path.dirname(p), { recursive: true });
          const tmp = p + '.tmp';
          fs.writeFileSync(tmp, JSON.stringify(obj, null, 2), 'utf8');
          fs.renameSync(tmp, p);
        };
        writeNoBom(CRED_PATH, { BaseUrl: credIn.baseUrl, Username: credIn.username, Password: credIn.password });
        writeNoBom(CONFIG_PATH, cfg);

        // 让当前进程立即使用新配置
        alistToken = null; alistTokenAt = 0;
        sizeCache = {}; sizeCacheLoaded = false;
        disksCache = { at: 0, data: [] };
        indexBuiltAt = 0; indexStatus.error = null;
        try { log('安装向导已保存配置: source=' + sourceMount + ' cache=' + cacheMount + ' root=' + cacheRoot + (createdCacheMount ? ' (新建本地挂载)' : '')); } catch { /* ignore */ }

        return sendJson(res, 200, {
          ok: true, configured: true,
          values: { cacheRoot, contentDir, stateDir, alistBase: credIn.baseUrl, sourceMount, cacheMount },
          createdCacheMount,
        });
      } catch (e) {
        return sendJson(res, 200, { ok: false, error: String((e && e.message) || e) });
      }
    }

    const setupInfo = setupState();
    if (req.method === 'GET' && (url.pathname === '/setup' || url.pathname === '/setup.html')) {
      let html = '';
      try { html = fs.readFileSync(path.join(__dirname, 'setup.html'), 'utf8'); }
      catch { html = '<h1>setup.html 缺失</h1>'; }
      const buf = Buffer.from(html, 'utf8');
      res.writeHead(200, { 'content-type': 'text/html; charset=utf-8', 'content-length': buf.length, 'cache-control': 'no-store' });
      res.end(buf);
      return;
    }

    if (req.method === 'GET' && (url.pathname === '/' || url.pathname === '/index.html')) {
      if (!setupInfo.out.configured) {
        res.writeHead(302, { Location: '/setup', 'cache-control': 'no-store' });
        res.end();
        return;
      }
      let html = '';
      try { html = fs.readFileSync(path.join(__dirname, 'index.html'), 'utf8'); }
      catch { html = '<h1>index.html 缺失</h1>'; }
      const buf = Buffer.from(html, 'utf8');
      res.writeHead(200, { 'content-type': 'text/html; charset=utf-8', 'content-length': buf.length, 'cache-control': 'no-store' });
      res.end(buf);
      return;
    }

    if (!setupInfo.out.configured && url.pathname.startsWith('/api/') && url.pathname !== '/api/build') {
      return sendJson(res, 503, { ok: false, needsSetup: true, error: '尚未完成安装向导' });
    }

    // ---- 片名自动翻译（DeepSeek）----
const DEEPSEEK_BASE = process.env.DEEPSEEK_BASE_URL || 'https://api.deepseek.com';
const DEEPSEEK_MODEL = process.env.DEEPSEEK_MODEL || 'deepseek-chat';

function titlesPath() { return path.join(loadConfig().stateDir, 'titles.json'); }
function readTitles() { return readJson(titlesPath(), {}) || {}; }
function normTitleKey(name) {
  return String(name || '')
    .toLowerCase()
    .replace(/\b(19|20)\d{2}\b/g, ' ')
    .replace(/season\s*\d{1,2}/g, ' ')
    .replace(/\bs\d{1,2}\b/g, ' ')
    .replace(/[^a-z0-9]/g, '');
}

const LLM_CONF_PATH = path.resolve(__dirname, '..', 'llm.local.json');
function llmConf() {
  try { return readJson(LLM_CONF_PATH, {}) || {}; } catch { return {}; }
}

async function translateTitles(names) {
  const conf = llmConf();
  const key = process.env.DEEPSEEK_API_KEY || conf.apiKey || '';
  if (!key) throw new Error('没有可用的 DEEPSEEK_API_KEY（环境变量或 cache/llm.local.json）');
  const sys = '你是影视资料助手。把用户给出的影视剧英文名，翻译成中国大陆通行的官方简体中文译名。'
    + '要求：①优先用片方正式译名或豆瓣/TMDB 上的通用中文名，不要逐词直译；'
    + '②专有名词（人名、机器人名、组织名）用已有通行译法；'
    + '③只输出一个 JSON 对象，键必须是用户给出的原字符串，值是中文名；'
    + '④确实没有通行译名时值保留英文原名。不要输出 JSON 以外的任何文字。'
    + '示例：{"Murderbot":"杀戮人机","Hawkeye":"鹰眼","The Last of Us":"最后生还者"}';
  const body = {
    model: (llmConf().model || DEEPSEEK_MODEL),
    temperature: 0,
    messages: [
      { role: 'system', content: sys },
      { role: 'user', content: JSON.stringify(names) },
    ],
  };
  const base = conf.baseUrl || DEEPSEEK_BASE;
  const r = await fetch(base + '/chat/completions', {
    method: 'POST',
    headers: { 'content-type': 'application/json', authorization: 'Bearer ' + key },
    body: JSON.stringify(body),
    signal: AbortSignal.timeout(90000),
  });
  const j = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error('DeepSeek 返回 ' + r.status + ' ' + JSON.stringify(j).slice(0, 160));
  let txt = (j.choices && j.choices[0] && j.choices[0].message && j.choices[0].message.content) || '';
  txt = txt.trim().replace(/^```(?:json)?/i, '').replace(/```$/, '').trim();
  const s = txt.indexOf('{');
  const e = txt.lastIndexOf('}');
  if (s < 0 || e < 0) throw new Error('模型没有返回 JSON：' + txt.slice(0, 120));
  return JSON.parse(txt.slice(s, e + 1));
}

// 中文片名词表（state/titles.json：英文标题 -> 中文名），页面用来把 Loki 显示成「洛基」
    if (req.method === 'GET' && url.pathname === '/api/titles') {
      const cfg = loadConfig();
      const map = readJson(path.join(cfg.stateDir, 'titles.json'), {}) || {};
      return sendJson(res, 200, { ok: true, map });
    }

    // 批量翻译片名：body { names: ["Loki", ...] }，只翻词表里没有的，结果写回 titles.json
    if (req.method === 'POST' && url.pathname === '/api/titles/translate') {
      const body = await readBody(req);
      const names = Array.isArray(body.names) ? body.names.map((x) => String(x)).filter(Boolean) : [];
      const map = readTitles();
      const todo = [];
      for (const nm of names) {
        if (/[\u4e00-\u9fa5]/.test(nm)) continue;
        const k = normTitleKey(nm);
        if (!k || map[k]) continue;
        if (!todo.includes(nm)) todo.push(nm);
      }
      let added = 0;
      const errors = [];
      const batch = todo.slice(0, 40);
      if (batch.length) {
        try {
          const got = await translateTitles(batch);
          for (const [raw, zh] of Object.entries(got || {})) {
            const k = normTitleKey(raw);
            if (!k || !zh || typeof zh !== 'string') continue;
            if (/[\u4e00-\u9fa5]/.test(zh)) { map[k] = zh; added += 1; }
          }
          if (added) writeJson(titlesPath(), map);
        } catch (e) { errors.push(String(e && e.message || e)); }
      }
      return sendJson(res, 200, { ok: true, added, pending: Math.max(0, todo.length - batch.length), total: Object.keys(map).length, map, errors });
    }

    // 页面构建时间：前端据此判断自己的版本是否过期，过期就自动重载
    if (req.method === 'GET' && url.pathname === '/api/build') {
      let b = 0;
      try { b = Math.round(fs.statSync(path.join(__dirname, 'index.html')).mtimeMs); } catch { b = 0; }
      return sendJson(res, 200, { ok: true, build: b });
    }

    if (req.method === 'GET' && url.pathname === '/api/state') {
      return sendJson(res, 200, buildState());
    }

    // 影片库：按父目录聚合成「影片/剧集」，过滤掉小文件
    if (req.method === 'GET' && url.pathname === '/api/library') {
      const q = (url.searchParams.get('q') || '').trim().toLowerCase();
      const sort = url.searchParams.get('sort') || 'time';
      const kind = url.searchParams.get('kind') || 'all';
      const minMB = Number(url.searchParams.get('minmb'));
      const minBytes = (Number.isFinite(minMB) ? minMB : 200) * 1024 * 1024;
      const limit = Math.min(200, Number(url.searchParams.get('limit')) || 40);
      const offset = Math.max(0, Number(url.searchParams.get('offset')) || 0);

      const cfg = loadConfig();
      const idx = readIndex();
      // 索引缺失/为空/超过 6 小时都在后台重建（空索引或 AList 未就绪时不再等 6 小时）
      try { maybeBuildIndex(6 * 3600 * 1000); } catch { /* 重建失败不影响本次返回 */ }
      let files = ((idx && idx.entries) || []).filter((e) => !e.isDir && (e.size || 0) >= minBytes);

      const isSample = (n) => /(^|[.\s_-])(sample|trailer|preview|预告|花絮|片花)([.\s_-]|$)/i.test(n);
      const isSeriesName = (n) => /[.\s_-](S\d{1,2}[.\s_-]?E\d{1,4}|EP?\d{1,4}|第\s*\d+\s*[集话])/i.test(n);
      files = files.filter((e) => !isSample(e.name));

      const parentOf = (vp) => vp.replace(/\/[^/]+$/, '');
      const baseOf = (p) => (p.split('/').filter(Boolean).pop() || p);
      const yearOf = (n) => { const m = String(n).match(/(19|20)\d{2}/); return m ? Number(m[0]) : 0; };

      const groups = new Map();
      for (const f of files) {
        const dir = parentOf(f.vpath);
        const dirName = baseOf(dir);
        // 目录太泛（挂载根、影视根）时用文件名当标题
        const generic = (dir === cfg.sourceMount) || /^(影视|电影|剧集|视频|Movies|TV)$/i.test(dirName) || dirName.length < 2;
        const title = generic ? f.name : dirName;
        const g = groups.get(dir) || { dir, title, kind: 'movie', files: [], size: 0, modified: null };
        g.files.push(f);
        g.size += Number(f.size) || 0;
        if (f.modified && (!g.modified || f.modified > g.modified)) g.modified = f.modified;
        if (generic) g.kind = 'movie'; else if (g.files.length > 1 || isSeriesName(f.name)) g.kind = 'series';
        groups.set(dir, g);
      }

      let list = [...groups.values()];
      if (kind === 'series') list = list.filter((g) => g.kind === 'series');
      else if (kind === 'movie') list = list.filter((g) => g.kind === 'movie');
      if (q) {
        list = list.filter((g) =>
          g.title.toLowerCase().includes(q) ||
          g.files.some((f) => f.name.toLowerCase().includes(q) || f.vpath.toLowerCase().includes(q)));
      }

      const cmp = {
        name: (a, b) => a.title.localeCompare(b.title, 'zh-CN'),
        size: (a, b) => b.size - a.size,
        year: (a, b) => yearOf(b.title) - yearOf(a.title),
        time: (a, b) => String(b.modified || '').localeCompare(String(a.modified || '')),
      };
      list.sort(cmp[sort] || cmp.time);

      const total = list.length;
      return sendJson(res, 200, {
        ok: true, total, offset, limit,
        indexing: indexStatus.building,
        progress: { dirs: indexStatus.dirs, found: indexStatus.found, error: indexStatus.error },
        builtAt: idx && idx.builtAt ? idx.builtAt : null,
        items: list.slice(offset, offset + limit).map((g) => ({
          kind: g.kind,
          title: g.title,
          dir: g.dir,
          count: g.files.length,
          size: g.size,
          modified: g.modified,
          files: g.files.slice(0, 60).map((f) => ({ name: f.name, vpath: f.vpath, size: f.size || 0 })),
        })),
      });
    }
    if (req.method === 'GET' && url.pathname === '/api/browse') {
      const cfg = loadConfig();
      const p = url.searchParams.get('path') || cfg.sourceMount;
      const force = url.searchParams.get('refresh') === '1';
      if (!p.startsWith(cfg.sourceMount)) return sendJson(res, 400, { ok: false, error: '只能浏览缓存来源目录' });
      const entries = await alistList(cfg, p, force);
      const out = entries
        .filter((e) => e.is_dir || videoExtsOf(cfg).includes(path.extname(e.name).toLowerCase()))
        .map((e) => ({
          name: e.name,
          isDir: !!e.is_dir,
          size: Number(e.size) || 0,
          modified: e.modified || e.created || null,
          vpath: p.replace(/\/+$/, '') + '/' + e.name,
        }))
        .sort((a, b) => (a.isDir === b.isDir ? a.name.localeCompare(b.name) : a.isDir ? -1 : 1));
      const parent = p === cfg.sourceMount ? null : p.replace(/\/[^/]+$/, '') || cfg.sourceMount;
      return sendJson(res, 200, { ok: true, path: p, parent, entries: out });
    }

    if (req.method === 'GET' && url.pathname === '/api/search') {
      const q = (url.searchParams.get('q') || '').trim().toLowerCase();
      const idx = readIndex();
      const builtAt = idx && idx.builtAt && Array.isArray(idx.entries) && idx.entries.length ? Date.parse(idx.builtAt) : 0;
      try { maybeBuildIndex(12 * 3600 * 1000); } catch { /* 后台跑，不阻塞 */ }
      const all = (idx && Array.isArray(idx.entries)) ? idx.entries : [];
      const results = q
        ? all.filter((e) => e.name.toLowerCase().includes(q) || e.vpath.toLowerCase().includes(q)).slice(0, 300)
        : [];
      return sendJson(res, 200, {
        ok: true,
        query: q,
        results,
        indexing: indexStatus.building,
        progress: { dirs: indexStatus.dirs, found: indexStatus.found, error: indexStatus.error },
        total: all.length,
        builtAt: builtAt ? new Date(builtAt).toISOString() : null,
      });
    }

    if (req.method === 'GET' && url.pathname === '/api/index/status') {
      const idx = readIndex();
      const entries = Array.isArray(idx && idx.entries) ? idx.entries : [];
      return sendJson(res, 200, {
        ok: true,
        indexing: indexStatus.building,
        progress: { dirs: indexStatus.dirs, found: indexStatus.found, error: indexStatus.error },
        builtAt: idx && idx.builtAt ? idx.builtAt : null,
        entries: entries.length,
        videos: entries.filter((e) => !e.isDir).length,
      });
    }

    if (req.method === 'POST' && url.pathname === '/api/search/rebuild') {
      if (!indexStatus.building) { lastIndexAttemptAt = 0; buildIndex(); }
      return sendJson(res, 200, { ok: true, indexing: true });
    }

    if (req.method === 'POST' && url.pathname === '/api/task/action') {
      const body = await readBody(req);
      const vp = String(body.path || '');
      const action = String(body.action || '');
      if (!vp.includes('/')) return sendJson(res, 400, { ok: false, error: '缺少 path' });
      try {
        if (action === 'cancel') {
          cancelTask(vp);
          return sendJson(res, 200, { ok: true, action });
        }
        const r = setTaskState(vp, action);
        if (r === false) return sendJson(res, 200, { ok: false, error: '任务不存在' });
        return sendJson(res, 200, { ok: true, action });
      } catch (e) {
        return sendJson(res, 200, { ok: false, error: String((e && e.message) || e) });
      }
    }

    if (req.method === 'POST' && url.pathname === '/api/task/priority') {
      const body = await readBody(req);
      try {
        const ok = setTaskPriority(String(body.path || ''), String(body.level || 'normal'));
        if (ok === false) return sendJson(res, 200, { ok: false, error: '任务不存在' });
        return sendJson(res, 200, { ok: true });
      } catch (e) {
        return sendJson(res, 200, { ok: false, error: String((e && e.message) || e) });
      }
    }

    // 立即下载：清掉退避与失败计数、优先级拉满，并马上拉起下载进程（不等调度器节拍）。
    // 用户的诉求是「我点了就必须开始下」，所以这里不受低速阈值打断（传给子进程 -Force）。
    if (req.method === 'POST' && url.pathname === '/api/task/now') {
      const body = await readBody(req);
      const vp = String(body.path || '');
      if (!vp.includes('/')) return sendJson(res, 400, { ok: false, error: '缺少 path' });
      try {
        const cfg = loadConfig();
        const catPath = stateFile(cfg, 'catalog.json');
        const cat = readJson(catPath, { files: {} });
        const e = cat.files && cat.files[vp];
        if (!e) return sendJson(res, 200, { ok: false, error: '任务不存在（请先加入片单）' });
        e.state = 'pending';
        e.priority = 999;
        e.nextAttemptAt = null;
        e.failCount = 0;
        e.lastError = '';
        writeJson(catPath, cat);

        // 中文路径不能走命令行参数（PS5.1 会变问号），写 UTF-8 文件让子进程自己读
        const hash = crypto.createHash('md5').update(vp, 'utf8').digest('hex').slice(0, 12);
        const argPath = path.join(cfg.stateDir, 'task-' + hash + '.arg');
        fs.writeFileSync(argPath, vp, 'utf8');

        const candidates = [
          path.join(CACHE_DIR, 'engine', 'cache-sync.ps1'),
          path.join(CACHE_DIR, 'cache-sync.ps1'),
        ];
        const script = candidates.find((p) => fs.existsSync(p)) || candidates[0];
        const child = spawn('powershell.exe', [
          '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
          '-File', script, '-TaskFile', argPath, '-ConfigFile', CONFIG_PATH, '-RunSeconds', '0', '-Force',
        ], { detached: true, stdio: 'ignore', windowsHide: true });
        child.unref();
        log('立即下载 pid=' + child.pid + ' ' + vp);
        return sendJson(res, 200, { ok: true, pid: child.pid });
      } catch (err) {
        return sendJson(res, 200, { ok: false, error: String((err && err.message) || err) });
      }
    }

    if (req.method === 'GET' && url.pathname === '/api/settings') {
      return sendJson(res, 200, { ok: true, ...getSettings() });
    }

    if (req.method === 'POST' && url.pathname === '/api/settings') {
      const body = await readBody(req);
      try {
        const changed = saveSettings(body || {});
        return sendJson(res, 200, { ok: true, changed });
      } catch (e) {
        // 校验类错误回 200 + ok:false，前端才能把中文原因弹出来
        return sendJson(res, 200, { ok: false, error: String((e && e.message) || e) });
      }
    }

    // 批量取消「还没开始下载」的排队任务（有进度的不动）
    if (req.method === 'POST' && url.pathname === '/api/tasks/cancel-pending') {
      const cfg = loadConfig();
      const catPath = stateFile(cfg, 'catalog.json');
      const cat = readJson(catPath, { files: {} });
      const tombPath = stateFile(cfg, 'cancelled.json');
      const tomb = readJson(tombPath, { items: [] });
      const items = Array.isArray(tomb.items) ? tomb.items : [];
      const now = new Date().toISOString();
      const removed = [];
      for (const [vp, e] of Object.entries(cat.files || {})) {
        if (!e || e.state === 'done') continue;
        if (e.state === 'downloading') continue;
        const fp = safeLocalPath(String(e.localPath || ''));
        let have = 0;
        if (fp) {
          try {
            const dir = path.dirname(fp);
            const base = path.basename(fp).replace(/\.[^.]+$/, '');
            for (const f of fs.readdirSync(toLongPath(dir))) {
              if (f.startsWith(base + '.') && f.endsWith('.part')) { have = 1; break; }
              const d = path.join(dir, f);
              if (f.startsWith(base) && fs.statSync(toLongPath(d)).isDirectory()) { have = 1; break; }
            }
          } catch { /* 目录不存在=没开始 */ }
        }
        if (have) continue;
        delete cat.files[vp];
        removed.push(vp);
        if (!items.some((x) => x.vpath === vp)) items.push({ vpath: vp, at: now });
      }
      if (removed.length) {
        writeJson(catPath, cat);
        writeJson(tombPath, { items: items.slice(-400) });
        log('批量取消排队 ' + removed.length + ' 部');
      }
      return sendJson(res, 200, { ok: true, removed: removed.length });
    }

    if (req.method === 'POST' && url.pathname === '/api/run') {
      // 先写旗标：守护进程常驻时 schtasks /run 不起作用（任务已在运行），
      // 守护进程每轮会检查这个文件，发现就立刻再来一轮。
      try {
        const cfg0 = loadConfig();
        fs.writeFileSync(path.join(cfg0.stateDir, 'run-now.flag'), String(Date.now()));
      } catch (e) { log('写触发旗标失败: ' + e.message); }
      // schtasks 兜底：守护进程没在跑时用它拉起
      execFile('schtasks.exe', ['/run', '/tn', (process.env.REELCACHE_SYNC_TASK || 'Reelcache-Sync')], { windowsHide: true }, (err) => {
        if (err) log('手动触发失败: ' + err.message);
        else log('手动触发了一轮下载');
      });
      return sendJson(res, 200, { ok: true, triggered: true });
    }

    if (req.method === 'POST' && url.pathname === '/api/watchlist/add') {
      const body = await readBody(req);
      const cfgW = loadConfig();
      const raw = Array.isArray(body.paths) ? body.paths : [];
      const valid = [];
      const rejected = [];
      for (const p0 of raw) {
        const p = String(p0 || '');
        if (p.startsWith(cfgW.sourceMount + '/')) valid.push(p);
        else rejected.push(p);
      }
      const added = addToWatchlist(valid);
      if (rejected.length) log('片单忽略非法路径 ' + rejected.length + ' 条');
      // 关键：用户明确加入片单 = 撤销从前的取消墓碑，否则 sync 下一轮会把任务当"已取消"删掉
      if (valid.length) {
        try {
          const tp = stateFile(cfgW, 'cancelled.json');
          const tomb = readJson(tp, { items: [] });
          const before = Array.isArray(tomb.items) ? tomb.items.length : 0;
          if (before) {
            const set = new Set(valid);
            tomb.items = tomb.items.filter((x) => !set.has(x.vpath));
            if (tomb.items.length !== before) {
              writeJson(tp, tomb);
              log('加入片单同时撤销墓碑 ' + (before - tomb.items.length) + ' 条');
            }
          }
        } catch (e) { log('撤销墓碑失败: ' + (e && e.message)); }
      }
      return sendJson(res, 200, { ok: true, added, rejected: rejected.length });
    }

    if (req.method === 'POST' && url.pathname === '/api/watchlist/remove') {
      const body = await readBody(req);
      return sendJson(res, 200, { ok: true, removed: removeFromWatchlist(String(body.path || '')) });
    }

    // 判断「源目录里有没有可补的外挂字幕」，供页面区分「可补字幕 / 源无字幕」
    if (req.method === 'POST' && url.pathname === '/api/cache/subcheck') {
      const body = await readBody(req);
      const vpath = String(body.path || '');
      const cfg = loadConfig();
      const dir = vpath.replace(/\/[^/]+$/, '');
      const base = path.basename(vpath).replace(/\.[^.]+$/, '');
      const now = Date.now();
      let ent = subProbeCache.get(dir);
      if (!ent || now - ent.at > 600000) {
        try {
          const list = await alistList(cfg, dir, false);
          ent = { at: now, names: list.filter((e) => !e.is_dir).map((e) => String(e.name || '')) };
          subProbeCache.set(dir, ent);
        } catch (e) {
          return sendJson(res, 200, { ok: false, error: '读取源目录失败' });
        }
      }
      const exts = ['.ass', '.srt', '.ssa', '.sup', '.idx', '.sub'];
      const can = ent.names.some((nm) => exts.includes(path.extname(nm).toLowerCase()) && nm.toLowerCase().startsWith(base.toLowerCase()));
      return sendJson(res, 200, { ok: true, canSupplement: can });
    }
    // 给「已缓存」的影片补下外挂字幕（同名同目录，扩展名白名单）
    if (req.method === 'POST' && url.pathname === '/api/cache/sidecars') {
      const body = await readBody(req);
      const vpath = String(body.path || '');
      const cfg = loadConfig();
      const local = toLocalPath(cfg, vpath);
      const resolvedSub = local ? resolveExistingVideo(cfg, vpath, local) : { actual: '' };
      if (!local || !resolvedSub.actual) return sendJson(res, 200, { ok: false, error: '本地缓存文件不存在' });

      const dir = vpath.replace(/\/[^/]+$/, '');
      const fname = path.basename(vpath);
      const base = fname.replace(/\.[^.]+$/, '');
      const suffix = typeof cfg.localNameSuffix === 'string' ? cfg.localNameSuffix : '';
      const targetDir = path.dirname(resolvedSub.actual);
      const exts = ['.ass', '.srt', '.ssa', '.sup', '.idx', '.sub'];

      let entries;
      try { entries = await alistList(cfg, dir, true); }
      catch (e) { return sendJson(res, 200, { ok: false, error: '读取源目录失败：' + e.message }); }

      const cred = JSON.parse(fs.readFileSync(CRED_PATH, 'utf8'));
      const auth = 'Basic ' + Buffer.from(cred.Username + ':' + cred.Password).toString('base64');
      const out = [];
      for (const e of entries) {
        if (e.is_dir) continue;
        const nm = String(e.name || '');
        if (!exts.includes(path.extname(nm).toLowerCase())) continue;
        if (!nm.toLowerCase().startsWith(base.toLowerCase())) continue;
        const targetName = base + suffix + nm.slice(base.length);
        const target = path.join(targetDir, targetName);
        if (fs.existsSync(toLongPath(target))) { out.push({ name: targetName, status: 'exists' }); continue; }
        try {
          const rel = '/dav' + dir + '/' + nm;
          const u = cfg.alistBase.replace(/\/$/, '') + rel.split('/').map(encodeURIComponent).join('/');
          const r2 = await fetch(u, { headers: { authorization: auth } });
          if (!r2.ok) throw new Error('HTTP ' + r2.status);
          const buf = Buffer.from(await r2.arrayBuffer());
          fs.writeFileSync(toLongPath(target), buf);
          out.push({ name: targetName, status: 'saved', size: buf.length });
        } catch (e2) {
          out.push({ name: nm, status: 'failed', error: e2.message });
        }
      }
      const saved = out.filter((x) => x.status === 'saved').length;
      log(`补字幕 ${vpath} → 新增 ${saved}，已存在 ${out.filter((x) => x.status === 'exists').length}，失败 ${out.filter((x) => x.status === 'failed').length}`);
      return sendJson(res, 200, { ok: true, items: out, saved });
    }
    if (req.method === 'POST' && url.pathname === '/api/cache/delete') {
      const body = await readBody(req);
      try {
        const del = deleteCached(String(body.path || ''));
        return sendJson(res, 200, del ? { ok: true, deleted: true } : { ok: false, deleted: false, error: '文件不存在' });
      } catch (e) {
        return sendJson(res, 200, { ok: false, deleted: false, error: String((e && e.message) || e) });
      }
    }

    sendJson(res, 404, { ok: false, error: 'not found' });
  } catch (err) {
    log('请求出错: ' + (err && err.message));
    try { sendJson(res, 500, { ok: false, error: String((err && err.message) || err) }); } catch { /* 已断开 */ }
  }
});

server.on('error', (err) => {
  log('服务启动失败: ' + err.message);
  process.exit(1);
});

server.listen(PORT, HOST, () => {
  log(`缓存管理页已启动 http://${HOST}:${PORT}`);
  console.log(`cache web listening on http://${HOST}:${PORT}`);
});
