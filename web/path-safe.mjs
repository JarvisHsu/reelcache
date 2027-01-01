// Windows 路径安全规则 —— 与 engine/cache-lib.ps1 的 ConvertTo-WinSafeSegment / ConvertTo-SafeLocalPath 同规则。
// 独立成模块：web/server.mjs 与 web/path-safe-test.mjs 共用，防止 JS 侧与 PowerShell 侧再次漂移。
import path from 'node:path';

// 与 examples/cache-config.example.json 的 videoExtensions 一致。
// 配置缺这个键（旧版本升级 / 按 docs/configuration.md 手写的最小配置）或写成空数组时回退默认，
// 否则所有文件都被判成「不是视频」→ /api/state 的 tasks 恒为空。
export const DEFAULT_VIDEO_EXTS = [
  '.mkv', '.mp4', '.ts', '.m2ts', '.avi', '.mov', '.wmv', '.flv', '.rmvb', '.iso', '.mpg', '.mpeg',
];

export function videoExtsOf(cfg) {
  const raw = cfg && Array.isArray(cfg.videoExtensions) ? cfg.videoExtensions : null;
  if (raw) {
    const list = raw.map((x) => String(x || '').trim().toLowerCase()).filter(Boolean);
    if (list.length) return list;
  }
  return DEFAULT_VIDEO_EXTS;
}

// 对应 cache-lib.ps1 ConvertTo-WinSafeSegment：
//   1) 非法字符 <>:"/\|?* 与控制字符 → _
//   2) 去掉每段末尾的空格和点（尾点目录在 Win32 普通 API 下解析不到）
//   3) 空 / . / .. → _
//   4) 保留设备名（CON/PRN/AUX/NUL/COM1-9/LPT1-9，看第一个点前的主干）→ 前缀 _
export function winSafeSegment(segment) {
  if (segment === null || segment === undefined) return '_';
  let s = String(segment).replace(/[<>:"/\\|?*\x00-\x1f]/g, '_');
  s = s.replace(/[ .]+$/, '');
  if (s === '' || s === '.' || s === '..') return '_';
  const base = s.split('.')[0];
  if (/^(?:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])$/i.test(base)) return '_' + s;
  return s;
}

// 对应 cache-lib.ps1 ConvertTo-SafeLocalPath：逐段清洗整条本地路径（保留盘符 / UNC / \\?\ 根）。
// 纯字符串处理（不依赖 path.win32），Linux 上也能测。
export function safeLocalPath(p) {
  if (typeof p !== 'string' || p.trim() === '') return p;
  let root = '';
  let m = /^(\\\\\?\\[A-Za-z]:[\\/])/.exec(p);
  if (m) root = m[1];
  if (!root) { m = /^[A-Za-z]:[\\/]/.exec(p); if (m) root = p.slice(0, 3); }
  if (!root) { m = /^(\\\\[^\\/]+[\\/][^\\/]+)(?=[\\/]|$)/.exec(p); if (m) root = m[1]; } // UNC \\server\share
  if (!root) return p;
  const rest = p.slice(root.length);
  const segs = rest.split(/[\\/]+/).filter((x) => x !== '').map(winSafeSegment);
  if (!segs.length) return p;
  return root.replace(/[\\/]+$/, '') + '\\' + segs.join('\\');
}

// 扩展长度路径前缀：Node 的 fs 走 Win32 普通 API，尾点目录/超 260 字符路径必须用 \\?\ 才能访问
export function toLongPath(p) {
  if (typeof p !== 'string' || p === '') return p;
  if (process.platform !== 'win32') return p;
  if (p.startsWith('\\\\?\\')) return p;
  const abs = path.resolve(p);
  if (abs.startsWith('\\\\?\\')) return abs;
  if (abs.startsWith('\\\\')) return '\\\\?\\UNC\\' + abs.slice(2);
  if (/^[A-Za-z]:[\\/]/.test(abs)) return '\\\\?\\' + abs;
  return p;
}
