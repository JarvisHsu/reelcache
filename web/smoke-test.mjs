// 页面脚本烟囱测试：用桩 DOM 真跑一遍 index.html 的内联脚本，
// 捕获 ReferenceError / TypeError 这类“语法没错但运行时炸”的问题。
// 用法：node smoke-test.mjs        （需要 8088 在跑，会拉取真实 /api/state）
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const HTML = path.join(__dirname, 'index.html');
const API = process.env.CACHE_API || 'http://127.0.0.1:8088';

const html = fs.readFileSync(HTML, 'utf8');

// ---- CSS 完整性检查（血泪教训：注释后多打一个引号会让后续规则整条失效）----
function checkCss(src) {
  const problems = [];
  const m = src.match(/<style>([\s\S]*?)<\/style>/);
  if (!m) { problems.push('找不到 <style> 块'); return problems; }
  const css = m[1];
  const stray = [...css.matchAll(/\*\/\s*'/g)].length;
  if (stray > 0) problems.push('CSS 里有 ' + stray + ' 处「注释后紧跟单引号」，会让后续规则失效');
  let depth = 0;
  for (const ch of css) { if (ch === '{') depth++; else if (ch === '}') depth--; }
  if (depth !== 0) problems.push('CSS 花括号不平衡，净值 ' + depth);
  for (const sel of ['.card{', '.film{', '.ep.ready{', '.ep.nosub{', '.libhead{']) {
    if (!css.replace(/\s+/g, '').includes(sel.replace(/\s+/g, ''))) problems.push('缺少关键规则 ' + sel);
  }
  if (!/html\{background:var\(--bg\)\}/.test(css.replace(/\s+/g, ''))) problems.push('html 缺少主题背景色（内容少于一屏时底部会露白）');
  return problems;
}
const cssProblems = checkCss(html);
if (cssProblems.length) {
  console.error('❌ CSS 检查未通过：');
  for (const p of cssProblems) console.error('  - ' + p);
  process.exit(1);
}
console.log('✅ CSS 完整性检查通过');
const m = html.match(/<script>([\s\S]*)<\/script>/);
if (!m) { console.error('❌ index.html 里找不到 <script>'); process.exit(1); }
const script = m[1];

let state;
try {
  const r = await fetch(API + '/api/state');
  state = await r.json();
} catch (e) {
  console.error('❌ 拉不到 /api/state：' + e.message + '（先确认 8088 在跑）');
  process.exit(1);
}

function makeEl(tag = 'div') {
  const target = {
    tagName: tag, style: {}, dataset: {}, options: [], children: [],
    classList: { add() {}, remove() {}, contains() { return false; } },
    value: '', textContent: '', innerHTML: '', disabled: false, checked: false,
    clientWidth: 100, offsetWidth: 100,
  };
  return new Proxy(target, {
    get(t, k) {
      if (k in t) return t[k];
      if (k === 'appendChild' || k === 'append' || k === 'insertBefore') return (c) => c;
      if (k === 'addEventListener' || k === 'removeEventListener' || k === 'remove'
        || k === 'replaceWith' || k === 'replaceChildren' || k === 'focus' || k === 'setAttribute') return () => {};
      if (k === 'querySelectorAll') return () => [];
      if (k === 'querySelector') return () => makeEl();
      if (k === 'getAttribute') return () => null;
      if (k === 'closest') return () => null;
      if (k === 'contains') return () => false;
      return makeEl();
    },
    set(t, k, v) { t[k] = v; return true; },
  });
}

const cache = new Map();
const document = {
  querySelector(sel) { if (!cache.has(sel)) cache.set(sel, makeEl()); return cache.get(sel); },
  querySelectorAll() { return []; },
  createElement(t) { return makeEl(t); },
  createTextNode(t) { return { textContent: t }; },
  createDocumentFragment() { return makeEl('#fragment'); },
  addEventListener() {},
  body: makeEl(),
  documentElement: makeEl(),
  hidden: false,
};
const window = {
  location: { host: 'localhost:8088', origin: 'http://localhost:8088', protocol: 'http:' },
  matchMedia() { return { matches: false, addEventListener() {} }; },
  addEventListener() {},
  setTimeout, clearTimeout, setInterval, clearInterval,
  console,
};
// 注意：不要给 navigator 加 serviceWorker 属性，否则 'serviceWorker' in navigator 为真
const navigator = { userAgent: 'node', platform: 'Win32', maxTouchPoints: 0 };
const location = window.location;

async function fetchStub(url) {
  const body = String(url).includes('/api/state') ? state : { ok: true, items: [] };
  return { ok: true, status: 200, json: async () => body, text: async () => JSON.stringify(body) };
}

const errors = [];
process.on('uncaughtException', (e) => errors.push('uncaught: ' + e.stack));
process.on('unhandledRejection', (e) => errors.push('unhandled: ' + ((e && e.stack) || e)));

try {
  const fn = new Function(
    'document', 'window', 'navigator', 'location', 'fetch', 'console',
    'setTimeout', 'setInterval', 'clearTimeout', 'clearInterval',
    'alert', 'confirm', 'localStorage', 'history', 'requestAnimationFrame',
    script,
  );
  const consoleStub = {
    log: (...a) => console.log(...a),
    warn: (...a) => { errors.push('warn: ' + a.join(' ')); },
    error: (...a) => { errors.push('console.error: ' + a.map((x) => (x && x.stack) || x).join(' ')); },
  };
  fn(document, window, navigator, location, fetchStub, consoleStub,
    setTimeout, setInterval, clearTimeout, clearInterval,
    () => {}, () => true,
    { getItem() { return null; }, setItem() {} }, { replaceState() {} }, (cb) => setTimeout(cb, 0));
} catch (e) {
  errors.push('加载即抛错: ' + e.stack);
}

await new Promise((r) => setTimeout(r, 400));

if (errors.length) {
  console.error('❌ 发现 ' + errors.length + ' 个运行时错误：\n' + errors.join('\n---\n'));
  process.exit(1);
}
console.log('✅ 页面脚本运行 400ms 无运行时错误（tasks=' + (state.tasks || []).length + ', disks=' + (state.disks || []).length + '）');
process.exit(0);
