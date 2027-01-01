// Windows 路径清洗规则对照测试（纯函数，不依赖服务器/Windows）
// 规则来自 engine/cache-lib.ps1 的 ConvertTo-WinSafeSegment / ConvertTo-SafeLocalPath：
// 两边必须逐条一致，否则 web 侧与 PowerShell 侧对同一条目算出不同路径（#27）。
// 用法: node web/path-safe-test.mjs
import assert from 'node:assert/strict';
import { winSafeSegment, safeLocalPath, videoExtsOf, DEFAULT_VIDEO_EXTS } from './path-safe.mjs';

let pass = 0;
const fails = [];
function eq(name, actual, expected) {
  try {
    assert.equal(actual, expected);
    pass += 1;
    console.log('  ✅ ' + name);
  } catch {
    fails.push(`${name} :: got ${JSON.stringify(actual)} want ${JSON.stringify(expected)}`);
    console.log(`  ❌ ${name} :: got ${JSON.stringify(actual)} want ${JSON.stringify(expected)}`);
  }
}

console.log('=== winSafeSegment（逐段清洗）===');
eq('尾点去掉', winSafeSegment('MOVIE.2024.'), 'MOVIE.2024');
eq('尾空格去掉', winSafeSegment('name  '), 'name');
eq('尾点+空格反复去掉', winSafeSegment('name . . '), 'name');
eq('省略号尾巴', winSafeSegment('AUDIO LIST ... P...'), 'AUDIO LIST ... P');
eq('非法字符替换', winSafeSegment('a<b>c:d"e/f\\g|h?i*j'), 'a_b_c_d_e_f_g_h_i_j');
eq('控制字符替换', winSafeSegment('a\x01b\x1fc'), 'a_b_c');
eq('空字符串', winSafeSegment(''), '_');
eq('null', winSafeSegment(null), '_');
eq('全是点', winSafeSegment('...'), '_');
eq('单个点', winSafeSegment('.'), '_');
eq('双点', winSafeSegment('..'), '_');
eq('保留设备名 CON', winSafeSegment('CON'), '_CON');
eq('保留设备名带扩展名 con.mkv', winSafeSegment('con.mkv'), '_con.mkv');
eq('保留设备名 COM1', winSafeSegment('COM1.txt'), '_COM1.txt');
eq('COM10 不是保留名', winSafeSegment('COM10'), 'COM10');
eq('LPT9 是保留名', winSafeSegment('LPT9'), '_LPT9');
eq('中文正常保留', winSafeSegment('流浪地球2【本地】.mkv'), '流浪地球2【本地】.mkv');
eq('前导空格保留（只去尾部）', winSafeSegment('  foo  '), '  foo');

console.log('=== safeLocalPath（整条路径逐段清洗）===');
eq('尾点目录',
  safeLocalPath('D:\\MediaCache\\content\\影视\\__iso7__\\MOVIE.2024.\\MOVIE.2024.【本地】.mkv'),
  'D:\\MediaCache\\content\\影视\\__iso7__\\MOVIE.2024\\MOVIE.2024.【本地】.mkv');
eq('正常路径不变', safeLocalPath('D:\\MediaCache\\content\\影视\\a.mkv'), 'D:\\MediaCache\\content\\影视\\a.mkv');
eq('非法字符段', safeLocalPath('E:\\MC\\a?b\\c.mkv'), 'E:\\MC\\a_b\\c.mkv');
eq('扩展前缀根保留', safeLocalPath('\\\\?\\D:\\foo.\\bar'), '\\\\?\\D:\\foo\\bar');
eq('UNC 根保留', safeLocalPath('\\\\server\\share\\a.\\b'), '\\\\server\\share\\a\\b');
eq('盘符根路径不变', safeLocalPath('D:\\'), 'D:\\');
eq('空字符串', safeLocalPath(''), '');
eq('相对路径不处理', safeLocalPath('relative\\x.'), 'relative\\x.');
eq('多斜杠归一', safeLocalPath('D:\\a\\\\b./c'), 'D:\\a\\b\\c');

console.log('=== videoExtsOf（缺省回退默认值）===');
eq('缺 videoExtensions 回退默认', JSON.stringify(videoExtsOf({})), JSON.stringify(DEFAULT_VIDEO_EXTS));
eq('undefined 配置回退默认', JSON.stringify(videoExtsOf(undefined)), JSON.stringify(DEFAULT_VIDEO_EXTS));
eq('空数组回退默认', JSON.stringify(videoExtsOf({ videoExtensions: [] })), JSON.stringify(DEFAULT_VIDEO_EXTS));
eq('自定义列表转小写', JSON.stringify(videoExtsOf({ videoExtensions: ['.MKV', ' .MP4 ', ''] })), JSON.stringify(['.mkv', '.mp4']));
eq('默认列表含 .mkv', String(videoExtsOf({}).includes('.mkv')), 'true');

console.log('');
console.log(fails.length ? `❌ 失败 ${fails.length} 项 / 通过 ${pass} 项` : `✅ 全部通过 ${pass} 项`);
if (fails.length) { fails.forEach((f) => console.log('  - ' + f)); process.exit(1); }
