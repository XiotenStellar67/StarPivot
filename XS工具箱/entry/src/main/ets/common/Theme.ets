/**
 * XS工具箱 外观系统：色板、字号、预设与导航常量。
 *
 * 设计是「运行期可换肤」：用户在外观设置里选背景与强调色，applyThemeColors
 * 就地改写本模块的色板变量，界面靠一个 themeRev 计数器触发重绘。
 *
 * 色板变量用 export let 导出：ESM 的活引用保证别处读到的是最新值，
 * 但**写入只能发生在本模块内**（跨模块赋值无效）。所以：
 *   · 换肤 → applyThemeColors()
 *   · 改字号 → setFontScale()
 * 不要在外面直接给 BG / ACCENT / FS 赋值。
 */

// 主题色：深灰 × 金黄（XS UI 规格）—— 运行期可被「外观设置」改写，所以用 let
export let BG: string = '#26262A';
export let BG_DEEP: string = '#1F1F22';
export let CARD: string = '#333338';
export let CARD2: string = '#3D3D44';
export let ACCENT: string = '#FFC400';
export let ACCENT_DIM: string = '#D9A400';
export let ACCENT_SOFT: string = '#3A3418';
export let OKC: string = '#FFC400';
export let WARN: string = '#A9A9B2';
export let TEXT: string = '#F2F2F4';
export let MUTED: string = '#A9A9B2';
export let LINE: string = '#4A4A52';
export let ON_ACCENT: string = '#26262A';
export let DEL_BG: string = '#5A2A28';
export let DEL_TX: string = '#F2F2F4';
/** 字号缩放：外观设置里的字体大小。外部通过 setFontScale 改，不要直接赋值 ——
 *  ESM 的 export let 只能在本模块写，跨模块赋值会失效。 */
let FS: number = 1;

/** 设置字号缩放。step 是外观设置里的档位，不是倍数 */
export function setFontScale(scale: number): void {
  FS = scale > 0 ? scale : 1;
}

export function fsz(n: number): number {
  return Math.round(n * FS * 10) / 10;
}

export function hexToRgb(s: string): number[] {
  const h: string = s.startsWith('#') ? s.substring(1) : s;
  const r: number = Number.parseInt(h.substring(0, 2), 16);
  const g: number = Number.parseInt(h.substring(2, 4), 16);
  const b: number = Number.parseInt(h.substring(4, 6), 16);
  return [r, g, b];
}

export function rgbToHex(r: number, g: number, b: number): string {
  const clamp = (v: number): number => Math.max(0, Math.min(255, Math.round(v)));
  const h2 = (v: number): string => {
    const t: string = clamp(v).toString(16);
    return t.length === 1 ? ('0' + t) : t;
  };
  return '#' + h2(r) + h2(g) + h2(b);
}

/** 让颜色向白/黑偏移一个固定量，用来从背景色推导卡片、描边等层级 */
export function shift(s: string, delta: number): string {
  const c: number[] = hexToRgb(s);
  return rgbToHex(c[0] + delta, c[1] + delta, c[2] + delta);
}

export interface BgPreset {
  name: string;
  bg: string;
  deep: string;
}

export interface AccPreset {
  name: string;
  color: string;
}

export const BG_PRESETS: BgPreset[] = [
  { name: '深灰', bg: '#26262A', deep: '#1F1F22' },
  { name: '纯黑', bg: '#111114', deep: '#0B0B0D' },
  { name: '深蓝', bg: '#1B2333', deep: '#151B28' },
  { name: '墨绿', bg: '#1B2621', deep: '#151E1A' },
  { name: '暖褐', bg: '#2A2422', deep: '#211C1A' }
];

export const ACC_PRESETS: AccPreset[] = [
  { name: '金黄', color: '#FFC400' },
  { name: '青碧', color: '#33D1C6' },
  { name: '天蓝', color: '#5AA8FF' },
  { name: '品红', color: '#FF7AB6' },
  { name: '草绿', color: '#8ED65C' },
  { name: '橙红', color: '#FF8A4C' }
];

/**
 * 一级导航（重构后：6 个入口，一层到底）。
 *
 * 旧结构是「3 个顶层 Tab，其中『功能』里再放 7 个横向 chip」——
 * 等于把最常用的截屏/进程/文件锁在两层之后，手机上要先点 Tab 再点 chip，
 * 而且 chip 排到第 6 个就得横滑才看得见。放在 NAV_LABELS 里的 9 项还混了
 * 两种层级（前 7 个是子页、后 2 个是顶层），渲染处只能写 slice(0,7) 硬扛，
 * 加一项就错位。
 *
 * 现在统一成一层：
 *   0 总览   — 连接状态、设备概况、高频入口（新写）
 *   1 屏幕   — 截屏与注入
 *   2 设备   — 进程 + 应用（合并：都是「设备上跑着的东西」）
 *   3 文件   — 浏览与读写
 *   4 终端   — shell
 *   5 设置   — 连接、解锁、诊断、关于（合并低频项，不再各占一个主位）
 *
 * 规律：越常用越靠前，合并只发生在「用户心里本来就是一件事」的项之间。
 */
export const NAV_LABELS: string[] = ['总览', '屏幕', '设备', '文件', '终端', '设置'];
export const NAV_SUBS: string[] = [
  '状态与快捷入口',
  '截屏与注入',
  '进程与应用',
  '文件读写',
  'shell 终端',
  '连接、解锁与诊断'
];

export function applyThemeColors(bgIdx: number, accIdx: number): void {
  const bp: BgPreset = BG_PRESETS[bgIdx >= 0 && bgIdx < BG_PRESETS.length ? bgIdx : 0];
  const ap: AccPreset = ACC_PRESETS[accIdx >= 0 && accIdx < ACC_PRESETS.length ? accIdx : 0];
  BG = bp.bg;
  BG_DEEP = bp.deep;
  CARD = shift(bp.bg, 13);
  CARD2 = shift(bp.bg, 23);
  LINE = shift(bp.bg, 44);
  ACCENT = ap.color;
  OKC = ap.color;
  ACCENT_DIM = shift(ap.color, -30);
  ACCENT_SOFT = shift(bp.bg, 34);
  ON_ACCENT = '#1A1A1C';
  const c: number[] = hexToRgb(ap.color);
  // 高亮色偏亮时，其上文字用深色；偏暗时用浅色
  const lum: number = (c[0] * 299 + c[1] * 587 + c[2] * 114) / 1000;
  ON_ACCENT = lum > 150 ? '#17171A' : '#F7F7F8';
  DEL_BG = shift(BG, 20);
  DEL_TX = TEXT;
}

