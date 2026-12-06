#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""重签 StarPivot 主包 —— 连同内置工作模块一起换成你自己的华为调试签名。

为什么需要它
------------
华为商用设备的 bms 只信任华为 CA。应用内安装工作模块是 uid 2000 身份、走
完整严格校验，OpenHarmony 社区自签链必然被拒（9568257 fail to verify pkcs7
file），换 debug / release profile、加 -d 都无效。

主包当初能被 hdc 装上，是因为 hdcd(root) 特权通道对签名宽容。而应用内那次
没有这个特权。所以要让「应用内自装工作模块」成立，主包和内置工作模块必须
都换成**你自己华为账号的调试签名**——两层签名一致，bms 才会信任。

只重签主包不够：内置的 worker HAP 也必须使用同一套签名，并且主包里的
清单（sha256 / size）要跟着更新。这个脚本把三步一起做完。

材料从哪来
----------
用 DevEco Studio 的自动签名（File → Project Structure → Signing Configs →
Automatically generate signature，登录华为账号），会得到：

    debug.cer      证书（含叶子）
    debug.p7b      设备授权 Profile（已绑定你这台设备的 UDID）
    debug.p12      密钥库
    密钥别名        在 Signing Configs 里能看到，通常形如 debugKey

Profile 的 bundle-name 必须是 com.starpivot.hdctool.xs，且授权了你自己的设备。
自动签名在手机连着电脑时生成，天然带上你的设备。

⚠️ 换签名链 = 换应用身份
------------------------
AGC/调试签名的新包**不能覆盖升级**现在这个社区签名的主包，hdc install -r
会报签名不匹配。必须先卸载旧 app —— 那会清掉 token、hdc key、PIN、主题、
端口配置。动手前先在 app 里把这些记下来。

用法
----
交互（会逐项问路径、别名和两个密码，密码不回显）：

    python3 tools/resign-hap.py --hap StarPivot-1.2.7.1-signed.hap

一次给全：

    python3 tools/resign-hap.py \
      --hap  StarPivot-1.2.7.1-signed.hap \
      --cer  ~/sign/debug.cer \
      --p7b  ~/sign/debug.p7b \
      --keystore ~/sign/debug.p12 \
      --alias debugKey \
      --out  StarPivot-mine.hap

密码可用环境变量避免进 shell 历史：SP_KEYSTORE_PWD / SP_KEY_PWD。
不给就交互输入。
"""

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

WORKER_HAP = "resources/rawfile/starpivot-worker.hap"
WORKER_JSON = "resources/rawfile/starpivot-worker.json"


def die(msg):
    print(f"\n错误：{msg}", file=sys.stderr)
    sys.exit(1)


def find_java():
    for c in [
        os.environ.get("SP_JAVA"),
        os.environ.get("JAVA_HOME", "") + "/bin/java" if os.environ.get("JAVA_HOME") else None,
        shutil.which("java"),
        "/Applications/DevEco-Studio.app/Contents/jbr/Contents/Home/bin/java",
    ]:
        if c and Path(c).exists():
            return c
    die("找不到 java。装 JDK 或 DevEco Studio，或设 SP_JAVA 指向 java 可执行文件。")


def find_sign_tool():
    home = Path.home()
    cands = [
        os.environ.get("HAP_SIGN_TOOL"),
        str(home / "ohos/command-line-tools/sdk/default/openharmony/toolchains/lib/hap-sign-tool.jar"),
        "/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/toolchains/lib/hap-sign-tool.jar",
        str(home / "AppData/Local/Huawei/Sdk/openharmony/toolchains/lib/hap-sign-tool.jar"),
        str(home / "AppData/Local/OpenHarmony/Sdk/openharmony/toolchains/lib/hap-sign-tool.jar"),
    ]
    for c in cands:
        if c and Path(c).exists():
            return c
    die("找不到 hap-sign-tool.jar。设 HAP_SIGN_TOOL 指向它（在 DevEco 的 "
        "sdk/default/openharmony/toolchains/lib/ 下）。")


def ask(prompt, default=None, secret=False):
    if default:
        prompt = f"{prompt} [{default}]"
    prompt += "："
    if secret:
        import getpass
        v = getpass.getpass(prompt)
    else:
        v = input(prompt).strip()
    v = v or (default or "")
    if not v:
        die("这一项不能为空")
    return v


def sign_app(java, jar, src, dst, cer, p7b, keystore, alias, ks_pwd, key_pwd, alg):
    cmd = [
        java, "-jar", jar, "sign-app", "-mode", "localSign",
        "-keyAlias", alias, "-signAlg", alg,
        "-appCertFile", cer, "-profileFile", p7b,
        "-inFile", src, "-outFile", dst,
        "-keystoreFile", keystore,
        "-keyPwd", key_pwd, "-keystorePwd", ks_pwd,
    ]
    r = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace")
    out = (r.stdout or "") + (r.stderr or "")
    if r.returncode != 0 or "sign-app success" not in out:
        tail = "\n".join(out.strip().splitlines()[-12:])
        die(f"sign-app 失败（{Path(src).name}）：\n{tail}")
    return out


def verify_app(java, jar, hap):
    tmpd = Path(tempfile.mkdtemp(prefix="sp-verify-"))
    try:
        r = subprocess.run(
            [java, "-jar", jar, "verify-app", "-inFile", hap,
             "-outCertChain", str(tmpd / "c.cer"),
             "-outProfile", str(tmpd / "p.p7b")],
            capture_output=True, text=True, encoding="utf-8", errors="replace")
        out = (r.stdout or "") + (r.stderr or "")
        return "verify-app success" in out, out
    finally:
        shutil.rmtree(tmpd, ignore_errors=True)


def main():
    ap = argparse.ArgumentParser(add_help=True, description="重签 StarPivot 主包（含内置工作模块）")
    ap.add_argument("--hap", help="要重签的主包（含内置 worker）")
    ap.add_argument("--cer", help="你的证书 debug.cer")
    ap.add_argument("--p7b", help="你的设备授权 Profile debug.p7b")
    ap.add_argument("--keystore", help="你的密钥库 debug.p12/.jks")
    ap.add_argument("--alias", help="密钥别名")
    ap.add_argument("--out", help="输出文件名")
    ap.add_argument("--worker-only", action="store_true",
                    help="只重签独立的 worker HAP，不做「提取→回填→重签主包」。"
                         "手动安装场景（hdc install worker.hap / 小白调试助手）用它。")
    ap.add_argument("--algorithm", default="SHA256withECDSA",
                    help="签名算法，默认 SHA256withECDSA（RSA 密钥用 SHA256withRSA）")
    ap.add_argument("--java", help="java 可执行文件路径")
    ap.add_argument("--sign-tool", help="hap-sign-tool.jar 路径")
    a = ap.parse_args()

    if a.java:
        os.environ["SP_JAVA"] = a.java
    if a.sign_tool:
        os.environ["HAP_SIGN_TOOL"] = a.sign_tool

    hap = a.hap or ask("主包路径（如 StarPivot-1.2.7.1-signed.hap）")
    hap = str(Path(hap).expanduser())
    if not Path(hap).is_file():
        die(f"找不到 {hap}")

    if a.worker_only:
        # 手动安装路线：worker 是独立可装的附加模块，不做「提取→回填→重签主包」。
        # 应用自己签不了名，与其让它在机内搬运 750 KB 再被 bms 拒，不如把
        # worker 交给用户用 hdc / 小白手动装 —— 这里只负责把它换成用户自己的签名。
        java = find_java()
        jar = find_sign_tool()
        cer = str(Path(a.cer or ask("证书 .cer")).expanduser())
        p7b = str(Path(a.p7b or ask("Profile .p7b")).expanduser())
        ks = str(Path(a.keystore or ask("密钥库 .p12")).expanduser())
        alias = a.alias or ask("密钥别名", default="debugKey")
        for label, p in (("证书", cer), ("Profile", p7b), ("密钥库", ks)):
            if not Path(p).is_file():
                die(f"找不到{label}：{p}")
        ks_pwd = os.environ.get("SP_KEYSTORE_PWD") or ask("密钥库密码 KeystorePwd", secret=True)
        key_pwd = os.environ.get("SP_KEY_PWD") or ask("密钥密码 KeyPwd（通常与上面相同）", secret=True)
        op = Path(a.out) if a.out else Path(hap).with_name(
            Path(hap).stem + "-resigned.hap")
        if op.resolve() == Path(hap).resolve():
            die("输出不能覆盖输入包，换一个文件名。")
        print(f"\n工作模块 : {hap}  ({Path(hap).stat().st_size:,} B)")
        print(f"输出     : {op}\n")
        sign_app(java, jar, hap, str(op), cer, p7b, ks, alias,
                 ks_pwd, key_pwd, a.algorithm)
        verify_app(java, jar, str(op))
        print(f"\n[worker-only] 完成 → {op}")
        print("装法：先装主包，再 hdc install -r " + str(op.name)
              + "（或小白调试助手选这个文件）")
        return 0

    with zipfile.ZipFile(hap) as z:
        names = set(z.namelist())
        if WORKER_HAP not in names or WORKER_JSON not in names:
            die("这个包里没有内置工作模块。请用带 worker 的正式发布包"
                "（StarPivot-x.y.z-signed.hap）。")
        old_manifest = json.loads(z.read(WORKER_JSON))

    print(f"\n主包     : {hap}  ({Path(hap).stat().st_size:,} B)")
    print(f"内置模块 : {old_manifest.get('moduleName')} / "
          f"versionCode {old_manifest.get('versionCode')} / "
          f"{old_manifest.get('size'):,} B")
    print("\n需要你 DevEco 自动签名生成的三样材料（.cer / .p7b / .p12）。")
    print("Profile 必须匹配包名 com.starpivot.hdctool.xs 且授权了你这台设备。\n")

    cer = str(Path(a.cer or ask("证书 .cer")).expanduser())
    p7b = str(Path(a.p7b or ask("Profile .p7b")).expanduser())
    ks = str(Path(a.keystore or ask("密钥库 .p12")).expanduser())
    alias = a.alias or ask("密钥别名", default="debugKey")
    for label, p in (("证书", cer), ("Profile", p7b), ("密钥库", ks)):
        if not Path(p).is_file():
            die(f"找不到{label}：{p}")

    ks_pwd = os.environ.get("SP_KEYSTORE_PWD") or ask("密钥库密码 KeystorePwd", secret=True)
    key_pwd = os.environ.get("SP_KEY_PWD") or ask("密钥密码 KeyPwd（通常与上面相同）", secret=True)

    out = a.out or ask("输出文件名", default="StarPivot-resigned.hap")
    out = str(Path(out).expanduser())
    if Path(out).resolve() == Path(hap).resolve():
        die("输出不能覆盖输入包，换一个文件名。")

    java = find_java()
    jar = find_sign_tool()
    print(f"\njava     : {java}")
    print(f"签名工具 : {jar}\n")

    tmp = Path(tempfile.mkdtemp(prefix="sp-resign-"))
    try:
        # 1. 取出内置 worker
        with zipfile.ZipFile(hap) as z:
            (tmp / "worker.hap").write_bytes(z.read(WORKER_HAP))
        print("[1/4] 已取出内置工作模块")

        # 2. 用你的签名重签 worker
        sign_app(java, jar, str(tmp / "worker.hap"), str(tmp / "worker-new.hap"),
                 cer, p7b, ks, alias, ks_pwd, key_pwd, a.algorithm)
        wb = (tmp / "worker-new.hap").read_bytes()
        print(f"[2/4] 工作模块已重签  {len(wb):,} B")

        # 3. 更新清单 + 重打包主包（去掉旧签名块，等待重签）
        man = dict(old_manifest)
        man["sha256"] = hashlib.sha256(wb).hexdigest()
        man["size"] = len(wb)
        man_bytes = json.dumps(man, ensure_ascii=False, indent=2).encode("utf-8")

        with zipfile.ZipFile(hap) as zin, \
             zipfile.ZipFile(tmp / "main-unsigned.hap", "w", zipfile.ZIP_DEFLATED) as zout:
            for it in zin.infolist():
                if it.filename in (WORKER_HAP, WORKER_JSON):
                    data = wb if it.filename == WORKER_HAP else man_bytes
                else:
                    data = zin.read(it.filename)
                zi = zipfile.ZipInfo(it.filename, date_time=it.date_time)
                zi.compress_type = it.compress_type
                zi.external_attr = it.external_attr
                zi.internal_attr = it.internal_attr
                zi.create_system = it.create_system
                zout.writestr(zi, data)
        print(f"[3/4] 清单已更新  sha256={man['sha256'][:16]}…  {man['size']:,} B")

        # 4. 重签主包
        sign_app(java, jar, str(tmp / "main-unsigned.hap"), out,
                 cer, p7b, ks, alias, ks_pwd, key_pwd, a.algorithm)
        ok, vlog = verify_app(java, jar, out)
        print(f"[4/4] 主包已重签  {'校验通过' if ok else '校验未通过'}")
        if not ok:
            print(vlog[-600:])

        op = Path(out)
        size = op.stat().st_size
        sha = hashlib.sha256(op.read_bytes()).hexdigest()
        print(f"\n完成：{out}")
        print(f"  {size:,} B  sha256 {sha}")
        print("\n安装：")
        print("  1. 先在设备上卸载旧版（换签名链后不能覆盖升级）")
        print("  2. hdc install -r " + Path(out).name)
        print("  3. 进 app →「后台」页 → 点「激活后台」")
        print("     工作模块已是同一签名，应用内安装这次会被 bms 接受。")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    main()
