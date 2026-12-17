// 页面接口全流程测试：模拟每个按钮背后的调用，验证返回值与状态变化。
// 用法: node api-test.mjs   （需要 8088 在跑）
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { fileURLToPath } from 'node:url';

const BASE = process.env.CACHE_API || 'http://127.0.0.1:8088';
const __dirname = path.dirname(fileURLToPath(import.meta.url));
const CFG = path.resolve(__dirname, '..', 'cache-config.json');
const cfg = JSON.parse(fs.readFileSync(CFG, 'utf8'));

let pass = 0; const fails = [];
function ok(name, cond, detail) {
  if (cond) { pass++; console.log('  ✅ ' + name + (detail ? '  ' + detail : '')); }
  else { fails.push(name + (detail ? ' :: ' + detail : '')); console.log('  ❌ ' + name + (detail ? '  ' + detail : '')); }
}
async function call(method, url, body) {
  const r = await fetch(BASE + url, {
    method,
    headers: body ? { 'content-type': 'application/json; charset=utf-8' } : undefined,
    body: body ? JSON.stringify(body) : undefined,
  });
  let j = null;
  try { j = await r.json(); } catch { /* 非 JSON */ }
  return { status: r.status, json: j };
}

console.log('=== A. 基础接口 ===');
const st = await call('GET', '/api/state');
ok('/api/state 200', st.status === 200);
ok('返回 tasks/disks/counts', Array.isArray(st.json.tasks) && Array.isArray(st.json.disks) && !!st.json.counts);
const done = st.json.tasks.filter((t) => t.state === 'done');
ok('done 条目都有 rootLabel', done.every((t) => !!t.rootLabel), '共 ' + done.length + ' 条');
ok('disks 数量与配置一致', st.json.disks.length === (cfg.contentRoots || []).length);
if ((cfg.contentRoots || []).length) {
  const d0 = st.json.disks[0] || {};
  ok('磁盘容量/可用空间 > 0（服务账户下也不能误报 0）', Number(d0.totalGB) > 0 && Number(d0.freeGB) > 0, `totalGB=${d0.totalGB} freeGB=${d0.freeGB}`);
}
const stIdx = await call('GET', '/api/index/status');
ok('/api/index/status 200 且字段齐全', stIdx.status === 200 && stIdx.json && stIdx.json.ok === true
  && typeof stIdx.json.indexing === 'boolean' && !!stIdx.json.progress
  && typeof stIdx.json.progress.dirs === 'number' && typeof stIdx.json.progress.found === 'number',
  `indexing=${stIdx.json && stIdx.json.indexing} videos=${stIdx.json && stIdx.json.videos}`);
const libProbe = await call('GET', '/api/library?limit=1');
ok('/api/library 带索引元信息', libProbe.status === 200 && libProbe.json && typeof libProbe.json.indexing === 'boolean' && !!libProbe.json.progress && 'builtAt' in libProbe.json);
const setupSt = await call('GET', '/api/setup/status');
ok('/api/setup/status 200 且含 configured', setupSt.status === 200 && setupSt.json && setupSt.json.ok === true && typeof setupSt.json.configured === 'boolean' && Array.isArray(setupSt.json.missing));
const setupPage = await fetch(BASE + '/setup');
const setupText = await setupPage.text();
ok('GET /setup 白屏向导页', setupPage.status === 200 && /安装向导/.test(setupText) && /api\/setup\/apply/.test(setupText), 'HTTP ' + setupPage.status);

for (const u of ['/', '/lite', '/manifest.webmanifest', '/sw.js', '/icon-192.png', '/icon-512.png']) {
  const r = await fetch(BASE + u);
  ok('静态资源 ' + u, r.status === 200, 'HTTP ' + r.status);
}
const r404 = await fetch(BASE + '/../cache-config.json');
ok('路径穿越被拒', r404.status !== 200, 'HTTP ' + r404.status);

console.log('=== B. 任务操作（用临时条目，不碰真实缓存）===');
const fake = '/media/影视/__apitest__/fake.mkv';
const catalogPath = path.join(cfg.stateDir, 'catalog.json');
// 注意：只增删自己那条假任务，绝不把整份 catalog 覆盖回快照，
// 否则会把测试期间下载器写入的进度/状态全部回滚（曾经真的把正在下的任务"删掉"过）。
const before = JSON.parse(fs.readFileSync(catalogPath, 'utf8'));
before.files[fake] = {
  vpath: fake, localPath: path.join(cfg.contentDir, '影视', '__apitest__', 'fake 【本地】.mkv'),
  size: 1024, state: 'pending', priority: 0, source: 'play',
  lastQueued: new Date().toISOString(), completedAt: null, lastPlayed: null,
  nextAttemptAt: null, failCount: 0, lastError: null,
};
fs.writeFileSync(catalogPath, JSON.stringify(before, null, 2), 'utf8');

let r = await call('POST', '/api/task/action', { path: fake, action: 'pause' });
ok('暂停返回 ok', r.json && r.json.ok === true);
let s2 = await call('GET', '/api/state');
let t2 = s2.json.tasks.find((x) => x.vpath === fake);
ok('暂停后 state=paused', t2 && t2.state === 'paused', 'state=' + (t2 && t2.state));

r = await call('POST', '/api/task/action', { path: fake, action: 'resume' });
ok('继续返回 ok', r.json && r.json.ok === true);
s2 = await call('GET', '/api/state');
t2 = s2.json.tasks.find((x) => x.vpath === fake);
ok('继续后 state 不再是 paused', t2 && t2.state !== 'paused', 'state=' + (t2 && t2.state));

for (const lv of ['high', 'low', 'normal']) {
  r = await call('POST', '/api/task/priority', { path: fake, level: lv });
  const want = lv === 'high' ? 20 : lv === 'low' ? 0 : 10;
  s2 = await call('GET', '/api/state');
  t2 = s2.json.tasks.find((x) => x.vpath === fake);
  ok('优先级设为 ' + lv, r.json && r.json.ok && t2 && t2.priority === want, 'priority=' + (t2 && t2.priority));
}

r = await call('POST', '/api/task/action', { path: fake, action: 'cancel' });
ok('取消返回 ok', r.json && r.json.ok === true);
s2 = await call('GET', '/api/state');
ok('取消后条目消失', !s2.json.tasks.find((x) => x.vpath === fake));
const tomb = JSON.parse(fs.readFileSync(path.join(cfg.stateDir, 'cancelled.json'), 'utf8'));
ok('取消写入墓碑', (tomb.items || []).some((i) => i.vpath === fake));

console.log('=== C. 非法/异常输入 ===');
for (const [name, payload] of [
  ['空 path', {}],
  ['非本挂载', { path: '/not-a-mount/x.mkv', action: 'pause' }],
]) {
  const rr = await call('POST', '/api/task/action', payload);
  ok(name + ' 不 500', rr.status === 200 || rr.status === 400, 'HTTP ' + rr.status);
}
const badWl = await call('POST', '/api/watchlist/add', { paths: ['/bad/x.mkv'] });
ok('片单拒绝非法路径', badWl.json && badWl.json.added === 0 && badWl.json.rejected >= 1);

console.log('=== D. 片单 ===');
const realVp = (st.json.tasks[0] || {}).vpath;
if (realVp) {
  const wlBefore = (st.json.watchlist || []).some((x) => x.vpath === realVp);
  let rr = await call('POST', '/api/watchlist/add', { paths: [realVp] });
  ok('加入片单不报错（已在片单则去重为 0）', rr.json && rr.json.ok === true && (rr.json.added === 0 || rr.json.added === 1), 'added=' + (rr.json && rr.json.added));
  s2 = await call('GET', '/api/state');
  const w = s2.json.watchlist.find((x) => x.vpath === realVp);
  ok('片单里有 rootLabel', !!(w && w.rootLabel), 'rootLabel=' + (w && w.rootLabel));
  if (!wlBefore) {
    rr = await call('POST', '/api/watchlist/remove', { path: realVp });
    ok('移出片单 ok', rr.json && rr.json.removed === true);
  } else {
    ok('移出片单（原本就在片单里，跳过删除以免误删用户数据）', true);
  }
}

console.log('=== E. 设置 ===');
const beforeCfg = JSON.parse(fs.readFileSync(CFG, 'utf8'));
const rb = await call('POST', '/api/settings', { retentionDays: beforeCfg.retentionDays });
ok('保存相同值 changed 为空', rb.json && Array.isArray(rb.json.changed) && rb.json.changed.length === 0);
const rEmpty = await call('POST', '/api/settings', { retentionDays: '' });
ok('空值被忽略', rEmpty.json && rEmpty.json.changed.length === 0);
const rClamp = await call('POST', '/api/settings', { retentionDays: 99999 });
const cfgAfter = JSON.parse(fs.readFileSync(CFG, 'utf8'));
ok('超范围被夹紧到 365', cfgAfter.retentionDays === 365, '值=' + cfgAfter.retentionDays);
await call('POST', '/api/settings', { retentionDays: beforeCfg.retentionDays });
ok('恢复原值', JSON.parse(fs.readFileSync(CFG, 'utf8')).retentionDays === beforeCfg.retentionDays);

console.log('=== F. 清理测试残留 ===');
const cleanup = JSON.parse(fs.readFileSync(catalogPath, 'utf8'));
if (cleanup.files) delete cleanup.files[fake];
fs.writeFileSync(catalogPath, JSON.stringify(cleanup, null, 2), 'utf8');
const tomb2 = JSON.parse(fs.readFileSync(path.join(cfg.stateDir, 'cancelled.json'), 'utf8'));
tomb2.items = (tomb2.items || []).filter((i) => i.vpath !== fake);
fs.writeFileSync(path.join(cfg.stateDir, 'cancelled.json'), JSON.stringify(tomb2, null, 2), 'utf8');
console.log('  已还原 catalog 与墓碑');

console.log('');
console.log(fails.length ? ('❌ 失败 ' + fails.length + ' 项 / 通过 ' + pass + ' 项') : ('✅ 全部通过 ' + pass + ' 项'));
if (fails.length) { console.log('失败明细:'); fails.forEach((f) => console.log('  - ' + f)); }
process.exit(fails.length ? 1 : 0);