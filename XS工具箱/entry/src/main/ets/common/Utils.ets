/**
 * XS工具箱 通用工具函数。
 *
 * 这些函数跟界面无关 —— 路径拼接、扩展名判断、ls 输出解析、大小格式化之类，
 * 原本散在 struct Index 里，靠 this 调用但从不碰任何状态。
 * 抽出来的好处是能单独读、单独改，也方便以后在别处复用。
 */

import { fileIo as fs } from '@kit.CoreFileKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { FileItem, AppEntry, ExecResult } from '../api/Client';

export function tokens(line: string): string[] {
    const out: string[] = [];
    let cur: string = '';
    for (let i = 0; i < line.length; i++) {
      const c: string = line.charAt(i);
      if (c === ' ' || c === '\t' || c === '\r') {
        if (cur.length > 0) {
          out.push(cur);
          cur = '';
        }
      } else {
        cur += c;
      }
    }
    if (cur.length > 0) {
      out.push(cur);
    }
    return out;
  }

export function dfxClassify(r: ExecResult): string {
    if (r.code === -1) {
      return '连接失败';
    }
    const merged: string = (r.out + ' ' + r.err).toLowerCase();
    if (merged.indexOf('permission denied') >= 0
      || merged.indexOf('permission check failed') >= 0
      || merged.indexOf('only supported for debug') >= 0
      || merged.indexOf('only support debug') >= 0
      || merged.indexOf('not authorized') >= 0
      || merged.indexOf('not allowed') >= 0
      || merged.indexOf('forbidden') >= 0
      || merged.indexOf('eacces') >= 0) {
      return '拒绝';
    }
    if (r.out.trim().length === 0) {
      return '空正文';
    }
    return '有数据';
  }

export function probePath(label: string, path: string): string {
    try {
      fs.statSync(path);
      return label + '：可见（exist = true）\n  ' + path;
    } catch (e) {
      const err = e as BusinessError;
      const code: number = err.code;
      const msg: string = err.message === undefined ? '' : err.message;
      let kind: string = '不可访问';
      if (code === 13900002) {
        kind = '不存在（ENOENT）';
      } else if (code === 13900012) {
        kind = '被拒绝（EACCES）';
      }
      return label + '：' + kind + '\n  errno = ' + String(code) + '  ' + msg + '\n  ' + path;
    }
  }

export function fontScaleOf(step: number): number {
    if (step <= 0) {
      return 0.9;
    }
    if (step >= 2) {
      return 1.16;
    }
    return 1;
  }

export function sq(s: string): string {
    return "'" + s.split("'").join("'\\''") + "'";
  }

export function num(v: string, dft: number): number {
    const n = parseInt(v);
    return isNaN(n) ? dft : n;
  }

export function parseLs(out: string): FileItem[] {
    const items: FileItem[] = [];
    const lines: string[] = out.split('\n');
    for (let i = 0; i < lines.length; i++) {
      const line: string = lines[i].trim();
      if (line.length === 0 || line.indexOf('total ') === 0) {
        continue;
      }
      const head: string = line.charAt(0);
      if (head !== 'd' && head !== '-' && head !== 'l') {
        continue;
      }
      const seg: string[] = line.split(' ');
      const parts: string[] = [];
      for (let k = 0; k < seg.length; k++) {
        if (seg[k].length > 0) {
          parts.push(seg[k]);
        }
      }
      if (parts.length < 8) {
        continue;
      }
      let name: string = '';
      for (let k = 7; k < parts.length; k++) {
        name += (k > 7 ? ' ' : '') + parts[k];
      }
      // 软链接形如 name -> target，只取链接名
      const arrow: number = name.indexOf(' -> ');
      if (arrow >= 0) {
        name = name.substring(0, arrow);
      }
      if (name === '.' || name === '..') {
        continue;
      }
      const item: FileItem = {
        name: name,
        isDir: head !== '-',
        size: parts[4],
        mode: parts[0]
      };
      items.push(item);
    }
    return items;
  }

export function joinPath(base: string, name: string): string {
    if (base.length === 0 || base === '/') {
      return '/' + name;
    }
    const b: string = base.endsWith('/') ? base.substring(0, base.length - 1) : base;
    return b + '/' + name;
  }

export function baseName(p: string): string {
    const i: number = p.lastIndexOf('/');
    return i >= 0 ? p.substring(i + 1) : p;
  }

export function extOf(nameOrPath: string): string {
    const slash: number = nameOrPath.lastIndexOf('/');
    const base: string = slash >= 0 ? nameOrPath.substring(slash + 1) : nameOrPath;
    const dot: number = base.lastIndexOf('.');
    return dot > 0 ? base.substring(dot + 1).toLowerCase() : '';
  }

export function isImageExt(e: string): boolean {
    const list: string[] =
      ['jpg', 'jpeg', 'png', 'webp', 'bmp', 'gif', 'heic', 'heif', 'svg', 'ico'];
    return list.indexOf(e) >= 0;
  }

export function isTextExt(e: string): boolean {
    const list: string[] = ['txt', 'log', 'json', 'json5', 'xml', 'md', 'ini', 'cfg', 'conf', 'prop',
      'sh', 'js', 'ts', 'ets', 'c', 'h', 'cpp', 'java', 'kt', 'yaml', 'yml', 'csv', 'html', 'css',
      'rs', 'go', 'py', 'gradle', 'toml', 'bat', 'txt'];
    return list.indexOf(e) >= 0;
  }

export function mimeOf(e: string): string {
    if (e === 'png') {
      return 'image/png';
    }
    if (e === 'webp') {
      return 'image/webp';
    }
    if (e === 'gif') {
      return 'image/gif';
    }
    if (e === 'bmp') {
      return 'image/bmp';
    }
    if (e === 'svg') {
      return 'image/svg+xml';
    }
    return 'image/jpeg';
  }

export function dirnameOf(p: string): string {
    const idx: number = p.lastIndexOf('/');
    return idx <= 0 ? '/' : p.substring(0, idx);
  }

export function fmtSize(s: string): string {
    const n: number = parseInt(s);
    if (isNaN(n)) {
      return s;
    }
    if (n < 1024) {
      return n + ' B';
    }
    if (n < 1024 * 1024) {
      return Math.round(n / 1024) + ' KB';
    }
    return (Math.round(n / 1024 / 1024 * 10) / 10) + ' MB';
  }

export function appTitle(it: AppEntry): string {
    if (it.label.length > 0) {
      return it.label;
    }
    // 没有可读名称时，用包名末段做个可读名
    const seg: string[] = it.bundleName.split('.');
    const last: string = seg.length > 0 ? seg[seg.length - 1] : it.bundleName;
    return last.length > 0 ? (last.charAt(0).toUpperCase() + last.substring(1)) : it.bundleName;
  }
