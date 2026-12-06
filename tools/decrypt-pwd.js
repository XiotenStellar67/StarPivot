// Decrypt DevEco/hvigor encrypted signing passwords using the local material dir.
// Mirrors hvigor-ohos-plugin/src/utils/decipher-util.js
const crypto = require('crypto');
const fs = require('fs');
const path = require('path');

const COMPONENT = new Int8Array([49, 243, 9, 115, 214, 175, 91, 184, 211, 190, 177, 88, 101, 131, 192, 119]);
const DIRS = ['fd', 'ac', 'ce'];

function readDirBytes(p) {
  if (!fs.existsSync(p) || !fs.statSync(p).isDirectory()) throw new Error('not a dir: ' + p);
  const e = fs.readdirSync(p).filter((x) => x !== '.DS_Store');
  if (e.length !== 1) throw new Error('expected 1 file in ' + p + ', got ' + e.length);
  return new Int8Array(fs.readFileSync(path.join(p, e[0])));
}

function xor(a, b) {
  if (a.byteLength !== b.byteLength) throw new Error('xor length mismatch');
  const out = new Int8Array(a.byteLength);
  for (let i = 0; i < a.byteLength; i++) out[i] = a[i] ^ b[i];
  return out;
}

function readFd(materialDir) {
  const fd = path.join(materialDir, 'fd');
  const subs = fs.readdirSync(fd).filter((x) => x !== '.DS_Store');
  if (subs.length !== 3) throw new Error('fd must have 3 subdirs, got ' + subs.length);
  return subs.map((s) => readDirBytes(path.join(fd, s)));
}

function getKey(materialDir) {
  const fdBytes = readFd(materialDir);
  const salt = readDirBytes(path.join(materialDir, 'ac'));
  const work = readDirBytes(path.join(materialDir, 'ce'));

  const parts = fdBytes.concat([COMPONENT]);
  let acc = xor(parts[0], parts[1]);
  for (let i = 2; i < parts.length; i++) acc = xor(acc, parts[i]);
  const rootKey = new Int8Array(crypto.pbkdf2Sync(Buffer.from(acc).toString(), salt, 10000, 16, 'sha256'));
  return new Int8Array(aesGcmDecrypt(rootKey, work));
}

function aesGcmDecrypt(key, buf) {
  const ivLen = ((255 & buf[0]) << 24) | ((255 & buf[1]) << 16) | ((255 & buf[2]) << 8) | (255 & buf[3]);
  const i = buf.length - 4 - ivLen;
  const iv = buf.slice(4, 4 + i);
  const d = crypto.createDecipheriv('aes-128-gcm', Buffer.from(key), Buffer.from(iv));
  d.setAuthTag(Buffer.from(buf.slice(buf.length - 16)));
  const out = Buffer.concat([d.update(Buffer.from(buf.subarray(4 + i, buf.length - 16))), d.final()]);
  return out;
}

function decryptPwd(materialDir, hex, name) {
  if (hex.length < 32) throw new Error('INVALID_DATA ' + name);
  if (hex.length % 2 !== 0) throw new Error('INVALID_PASSWORD_LENGTH ' + name);
  const key = getKey(materialDir);
  const data = new Int8Array(Buffer.from(hex, 'hex'));
  return aesGcmDecrypt(key, data).toString('utf-8');
}

const materialDir = process.argv[2];
const hexList = process.argv.slice(3);
for (const h of hexList) {
  try {
    console.log(decryptPwd(materialDir, h, 'pwd'));
  } catch (e) {
    console.log('ERR ' + e.message);
  }
}
