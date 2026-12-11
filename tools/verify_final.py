# -*- coding: utf-8 -*-
"""强化 verify_final.py：
- 修掉「onScroll( 永远 PASS」的假检查
- 加签名/profile 校验
- 加主包 debug/buildMode/bundleName、worker process 校验
- 加本轮关键修复的字节码探测
- 临时文件用 try/finally 清理
"""
import io, json, os, subprocess, sys, tempfile, zipfile, hashlib

DEVECO = r'D:\Program Files\Huawei\DevEco Studio'
JAVA = os.path.join(DEVECO, 'jbr', 'bin', 'java.exe')
JAR = os.path.join(DEVECO, 'sdk', 'default', 'openharmony', 'toolchains', 'lib', 'hap-sign-tool.jar')

# [SP-FIX-VERIFY-VERSION] 版本不再写死。
#
# 原实现把 REL/DBG/APP 路径与 VCODE/VNAME 固定成 1.2.7.31 / 10020101，
# 于是「原样跑一遍 verify_final.py 全 PASS」验证的其实是**上一版产物**，
# 换成 .32 之后如果不注意，拿到的 PASSED 与当前产物无关 —— 这是假证据。
# 现在优先按命令行参数，其次读 AppScope/app.json5，最后才回退到目录里最新的一组.
ROOT = r'D:\Work\StarPivot_gh'
RELEASE_DIR = os.path.join(ROOT, 'release')
BUNDLE = 'com.starpivot.hdctool.xs'


def _read_app_version():
    """从 AppScope/app.json5 读 versionCode / versionName，读不到返回 (0, '')。"""
    p = os.path.join(ROOT, 'AppScope', 'app.json5')
    if not os.path.exists(p):
        return 0, ''
    import re as _re
    raw = io.open(p, encoding='utf-8').read()
    mc = _re.search(r'"versionCode"\s*:\s*(\d+)', raw)
    mn = _re.search(r'"versionName"\s*:\s*"([^"]+)"', raw)
    return (int(mc.group(1)) if mc else 0), (mn.group(1) if mn else '')


def _resolve_identity():
    """确定要校验的版本：argv > app.json5 > 目录里最新的一组产物。"""
    if len(sys.argv) >= 3:
        return int(sys.argv[1]), sys.argv[2]
    code, name = _read_app_version()
    if code > 0 and name:
        return code, name
    # 兜底：扫 release 目录找版本号，取版本号最大的一组。
    #
    # [SP-FIX-VERIFY-SCAN] 原实现 best 初值是 (0, '')，随后比较 k > best[0]，
    # 而 k 是四元素 list、best[0] 是 int —— Python 3 里 list 与 int 不可比，
    # 一进目录扫描分支就抛 TypeError。主路径（argv / app.json5）掩盖了它，
    # 只有「两边都取不到」时才暴露，属于最难发现的那类假兜底。
    # 现在比较键与初值都用四元素 list。
    import re as _re
    best_key = [0, 0, 0, 0]
    best_name = ''
    if os.path.isdir(RELEASE_DIR):
        for fn in os.listdir(RELEASE_DIR):
            m = _re.match(r'StarPivot-(\d+\.\d+\.\d+(?:\.\d+)?)-release\.hap$', fn)
            if not m:
                continue
            parts = [int(x) for x in m.group(1).split('.')]
            k = (parts + [0, 0, 0, 0])[:4]
            if k > best_key:
                best_key = k
                best_name = m.group(1)
    # [SP-FIX-VERIFY-VCODE] 光有版本名不够 —— VCODE 若留在 0，
    # 后面所有 versionCode 断言都会拿 0 去比真实值，全部判错。
    # 从选中的 HAP 的 module.json 回读真实 code。
    if best_name:
        try:
            cand = os.path.join(RELEASE_DIR, "StarPivot-%s-release.hap" % best_name)
            if os.path.exists(cand):
                with zipfile.ZipFile(cand) as zz:
                    mm = json.loads(zz.read("module.json").decode("utf-8"))
                    real = mm.get("app", {}).get("versionCode", 0)
                    if isinstance(real, int) and real > 0:
                        return real, best_name
        except Exception:
            pass
    return 0, best_name


_vcode, _vname = _resolve_identity()
VCODE = _vcode
VNAME = _vname
REL = os.path.join(RELEASE_DIR, 'StarPivot-%s-release.hap' % VNAME)
DBG = os.path.join(RELEASE_DIR, 'StarPivot-%s-debug.hap' % VNAME)
APP = os.path.join(RELEASE_DIR, 'StarPivot-%s.app' % VNAME)

if not VNAME:
    sys.exit('无法确定要校验的版本：请显式传参 verify_final.py <versionCode> <versionName>，'
             '或检查 AppScope/app.json5')
print('=== 校验目标：%s / %s ===' % (VNAME, VCODE))
for _p in (REL, DBG, APP):
    if not os.path.exists(_p):
        sys.exit('产物不存在：' + _p)
TMP = tempfile.mkdtemp(prefix='spverify-')
fails = []


def chk(cond, msg):
    print(('  PASS  ' if cond else '  FAIL  ') + msg)
    if not cond:
        fails.append(msg)


def verify_sig(path, label):
    """调 hap-sign-tool 验签，并核对 profile 类型。"""
    safe = ''.join(c if c.isalnum() or c in '._-' else '_' for c in label)
    cer = os.path.join(TMP, safe + '.cer')
    p7b = os.path.join(TMP, safe + '.p7b')
    r = subprocess.run([JAVA, '-jar', JAR, 'verify-app', '-inFile', path,
                        '-outCertChain', cer, '-outProfile', p7b],
                       capture_output=True)
    out = (r.stdout + r.stderr).decode('utf-8', 'ignore')
    chk('verify-app success' in out, label + ' 签名校验通过')
    if os.path.exists(p7b):
        raw = io.open(p7b, 'rb').read()
        t = raw.decode('latin-1')
        want = '"type":"debug"' if 'debug' in label else '"type":"release"'
        chk(want in t, label + ' profile 类型正确（' + want + '）')


def inspect(path, label, expect_debug):
    print('=== %s ===' % label)
    want_bm = 'debug' if expect_debug else 'release'
    with zipfile.ZipFile(path) as z:
        mj = json.loads(z.read('module.json').decode('utf-8'))
        app, mod = mj['app'], mj['module']
        chk(app['versionCode'] == VCODE, 'main versionCode=%s' % app['versionCode'])
        chk(app['versionName'] == VNAME, 'main versionName=%s' % app['versionName'])
        chk(app.get('bundleName') == BUNDLE, 'main bundleName=%s' % app.get('bundleName'))
        chk(mod.get('name') == 'entry', 'main moduleName=%s' % mod.get('name'))
        # 主包的 debug 标志：debug 包 True、release 包 False
        chk(app.get('debug') is expect_debug, 'main debug=%s (expect %s)' % (app.get('debug'), expect_debug))

        man = json.loads(z.read('resources/rawfile/starpivot-worker.json').decode('utf-8'))
        chk(man.get('bundleName') == BUNDLE, 'manifest bundleName=%s' % man.get('bundleName'))
        chk(man.get('moduleName') == 'entry_test', 'manifest moduleName=%s' % man.get('moduleName'))
        chk(man['versionCode'] == VCODE, 'manifest versionCode=%s' % man['versionCode'])
        blob = z.read('resources/rawfile/starpivot-worker.hap')
        chk(hashlib.sha256(blob).hexdigest() == man['sha256'], 'manifest sha256 matches')
        chk(len(blob) == man['size'], 'manifest size matches')

        w_tmp = os.path.join(TMP, label.replace(' ', '_').replace('>', '').replace('/', '_') + '-worker.hap')
        with open(w_tmp, 'wb') as wf:
            wf.write(blob)
        verify_sig(w_tmp, ('debug' if expect_debug else 'release') + '-worker-' + label.replace(' ', '_'))

        w = zipfile.ZipFile(io.BytesIO(blob))
        wmj = json.loads(w.read('module.json').decode('utf-8'))
        wapp, wmod = wmj['app'], wmj['module']
        chk(wapp['versionCode'] == VCODE, 'worker versionCode=%s' % wapp['versionCode'])
        chk(wapp.get('bundleName') == BUNDLE, 'worker bundleName=%s' % wapp.get('bundleName'))
        chk(wapp.get('debug') is expect_debug, 'worker debug=%s (expect %s)' % (wapp.get('debug'), expect_debug))
        chk(wmod.get('name') == 'entry_test', 'worker moduleName=%s' % wmod.get('name'))
        chk(wmod.get('process') == ':worker', 'worker process=%s（独立进程）' % wmod.get('process'))
        chk('ets/sourceMaps.map' not in w.namelist(), 'worker sourceMaps stripped')
        wpi = json.loads(w.read('pack.info').decode('utf-8'))
        wver = wpi.get('summary', {}).get('app', {}).get('version', {})
        chk(wver.get('code') == VCODE and wver.get('name') == VNAME,
            'worker pack.info version=%s/%s' % (wver.get('code'), wver.get('name')))
        mods = [m['distro']['moduleName'] for m in wpi.get('summary', {}).get('modules', [])]
        chk(mods == ['entry_test'], 'worker pack.info modules=%s' % mods)

        wabc = w.read('ets/modules.abc')
        # 关键修复是否真进字节码（选本次修复独有的中文短语，避免与旧代码撞词）
        for k in ['lastCaptureError', 'Bad Gateway', 'startInternal', '等待在途任务',
                  'hdcd 会话无响应', '预算耗尽', 'api.stop 失败',
                  '网关启动过程中收到停止请求', '在途启动任务的参数与本次不同']:
            chk(k.encode() in wabc, 'worker abc has %s' % k)

        mabc = z.read('ets/modules.abc')
        # 真检查：新 API 必须在，旧 onPageScroll 必须不在
        chk(b'onDidScroll' in mabc, 'main abc has onDidScroll')
        chk(b'onScrollEdge' in mabc, 'main abc has onScrollEdge')
        chk(b'onScrollStop' in mabc, 'main abc has onScrollStop')
        chk(b'onPageScroll' not in mabc, 'main abc 无旧 onPageScroll')
        # [SP-FIX-VERIFY-MARKERS] 本轮（第六轮 P1 修补）新增的关键标记必须进字节码。
        #
        # 原来的检查只覆盖第五轮及更早的字符串，于是「本轮修没修进去」无法从产物上验证 ——
        # 换了产物也可能拿旧检查混过。这里补第六轮独有的标记，
        # 每条都选**改动本身引入**的短语/标识符，避免与旧代码撞词。
        # 只查**行为性**标记：错误文案与状态名会真正进入字节码，
        # 而源代码里的 // [SP-FIX-xxx] 注释会被 ArkTS 编译器整体剥离 ——
        # 用注释标签做检查必然恒假（我第一版就这么写错过，全 FAIL 才发现）。
        # 这也顺带说明：能在字节码里查到一段文案，只证明该分支的代码被编进去了，
        # 不证明它的判断逻辑正确 —— 语义仍需逻辑回归与真机验证。
        for k in ['安装命令未能确认送达', '安装无可信回执', '可连接，但 HTTP 未按时回包',
                  '探测总超时', 'cert-ambiguous', 'profile.type', 'bgLiveSeq',
                  '状态文件 stat 失败', '疑似事件循环阻塞', 'TCP 握手失败',
                  '未读出且收到']:
            chk(k.encode() in mabc, 'main abc has %s' % k)
        for k in ['resetNavScroll', 'bgCfgMustKeep', 'stopEpoch', 'hapModuleInfos',
                  '退回文本兜底', '前台看门狗停止拉起', '在途启动任务的参数与本次不同',
                  '网关启动过程中收到停止请求', 'Bad Gateway', 'SP-VER']:
            chk(k.encode() in mabc, 'main abc has %s' % k)


try:
    verify_sig(REL, 'release')
    verify_sig(DBG, 'debug')
    verify_sig(APP, 'releaseapp')
    inspect(REL, 'release.hap', False)
    inspect(DBG, 'debug.hap', True)

    print('=== .app ===')
    with zipfile.ZipFile(APP) as z:
        pi = json.loads(z.read('pack.info').decode('utf-8'))
        ver = pi['summary']['app']['version']
        chk(ver['code'] == VCODE, '.app pack.info code=%s' % ver['code'])
        chk(ver['name'] == VNAME, '.app pack.info name=%s' % ver['name'])
        inner = os.path.join(TMP, 'inner.hap')
        with open(inner, 'wb') as f:
            f.write(z.read('entry-default.hap'))
    inspect(inner, '.app -> entry-default.hap', False)
finally:
    import shutil
    shutil.rmtree(TMP, ignore_errors=True)

# ── [SP-FIX-BUNDLED-VERIFY] 随包分发的 entry_worker 模块专项校验 ──────────
# 这一节是「后台托管能不能用」的直接证据：worker 必须是 .app 里的正式模块，
# 而不是靠运行时侧载的测试模块。
print()
print('=== entry_worker（随包分发模块）===')
try:
    with zipfile.ZipFile(APP) as za:
        names = za.namelist()
        chk('entry_worker-default.hap' in names,
            '.app 内含 entry_worker-default.hap（随包分发的前提）')
        fpi2 = json.loads(za.read('pack.info').decode('utf-8'))
        mods2 = [m.get('distro', {}).get('moduleName')
                 for m in fpi2.get('summary', {}).get('modules', [])]
        chk('entry_worker' in mods2, '.app pack.info 声明了 entry_worker 模块（%s）' % mods2)
        if 'entry_worker-default.hap' in names:
            wb2 = za.read('entry_worker-default.hap')
            with zipfile.ZipFile(io.BytesIO(wb2)) as wz:
                wm = json.loads(wz.read('module.json').decode('utf-8'))
                wmod = wm.get('module', {})
                wapp = wm.get('app', {})
                chk(wmod.get('name') == 'entry_worker',
                    'entry_worker moduleName=%s' % wmod.get('name'))
                chk(wmod.get('type') == 'feature',
                    'entry_worker type=%s（必须 feature，测试模块不能随包分发）'
                    % wmod.get('type'))
                chk(wmod.get('process') == ':worker',
                    'entry_worker process=%s（独立进程）' % wmod.get('process'))
                chk('testRunner' not in wmod,
                    'entry_worker 没有 testRunner（不是测试模块）')
                chk(wapp.get('versionCode') == VCODE,
                    'entry_worker versionCode=%s' % wapp.get('versionCode'))
                chk(wapp.get('bundleName') == BUNDLE,
                    'entry_worker bundleName=%s' % wapp.get('bundleName'))
                perms = [p.get('name') for p in wmod.get('requestPermissions', [])]
                chk('ohos.permission.KEEP_BACKGROUND_RUNNING' in perms,
                    'entry_worker 声明 KEEP_BACKGROUND_RUNNING（长时任务前提）')
                abil = [a.get('name') for a in wmod.get('abilities', [])]
                chk('WorkerAbility' in abil,
                    'entry_worker 有 WorkerAbility 入口（%s）' % abil)
                modes = []
                for a in wmod.get('abilities', []):
                    modes.extend(a.get('backgroundModes', []))
                chk('dataTransfer' in modes,
                    'WorkerAbility backgroundModes 含 dataTransfer（%s）' % modes)
                # [SP-FIX-VERIFY-EXPORTED] aa start 拉不起 exported:false 的 Ability
                # （会报 10103001），worker 必须显式导出，否则后台根本起不来。
                wabils = wmod.get('abilities', [])
                wexp = None
                for a in wabils:
                    if a.get('name') == 'WorkerAbility':
                        wexp = a.get('exported')
                chk(wexp is True,
                    'WorkerAbility exported=%s（aa start 要求 true）' % wexp)
                if 'ets/modules.abc' in wz.namelist():
                    wabc = wz.read('ets/modules.abc')
                    chk(b'dataTransfer' in wabc,
                        'entry_worker abc 引用了 dataTransfer')
                    # dataTransfer 超过 10 分钟不更新进度会被系统撤回，
                    # 所以进度更新 API 必须真的被编进产物，不能只写在注释里。
                    chk(b'updateDataTransferProgress' in wabc,
                        'entry_worker abc 调用了 updateDataTransferProgress（进度心跳）')
                    chk('进度心跳 #'.encode('utf-8') in wabc,
                        'entry_worker abc 含进度心跳日志（证明定时器代码在产物内）')
                    chk(b'TestKit' not in wabc,
                        'entry_worker abc 无 TestKit 依赖（已脱离测试框架）')
                    chk(b'Driver' not in wabc,
                        'entry_worker abc 无 Driver 依赖（不再靠 uitest 会话）')
except Exception as e:
    chk(False, 'entry_worker 校验异常：%s' % e)

# ── [SP-FIX-VERIFY-HAR] 公共代码 HAR 化 + 构建脚本完整性 ────────────────────
# 这两项都是「产物看起来对、其实下一次打包就翻车」的类型，必须在源码层拦。
print()
print('=== 源码结构（公共库 HAR / 构建脚本）===')
try:
    import re as _re

    HAR_DIR = os.path.join(ROOT, 'starpivot_common')
    HAR_COMMON = os.path.join(HAR_DIR, 'src', 'main', 'ets', 'common')
    SHARED = ['ApiServer.ets', 'Broker.ets', 'Gateway.ets',
              'LocalHdc.ets', 'HotspotKeepAlive.ets', 'BackgroundSpec.ets']

    chk(os.path.isdir(HAR_DIR), '存在公共库模块 starpivot_common/')
    chk(os.path.exists(os.path.join(HAR_DIR, 'Index.ets')),
        'starpivot_common 有 Index.ets 出口')
    for f in SHARED:
        chk(os.path.exists(os.path.join(HAR_COMMON, f)),
            '公共库内含 %s' % f)
        chk(not os.path.exists(os.path.join(ROOT, 'entry', 'src', 'main', 'ets', 'common', f)),
            '%s 已从 entry 移出（避免两份拷贝漂移）' % f)

    for mod in ['entry', 'entry_worker']:
        op = os.path.join(ROOT, mod, 'oh-package.json5')
        raw = io.open(op, encoding='utf-8').read()
        chk('"starpivot_common"' in raw, '%s 依赖 starpivot_common' % mod)

    # 跨模块相对导入是 ArkTS 明令不支持的用法，扫一遍确认没有复活
    BAD = _re.compile(r"from\s+'(?:\.\./)+(?:[^']*/)?(?:%s)'"
                      % '|'.join(f[:-4] for f in SHARED))
    bad_hits = []
    for mod in ['entry', 'entry_worker']:
        base = os.path.join(ROOT, mod, 'src')
        for dp, dn, fn in os.walk(base):
            for f in fn:
                if not f.endswith('.ets'):
                    continue
                p = os.path.join(dp, f)
                if BAD.search(io.open(p, encoding='utf-8').read()):
                    bad_hits.append(os.path.relpath(p, ROOT))
    chk(not bad_hits,
        '没有跨模块相对导入残留%s' % ('' if not bad_hits else '（%s）' % bad_hits))

    # build.ps1 曾经只构建 entry，导致 .app 里根本没有 worker
    bp = os.path.join(ROOT, 'build.ps1')
    braw = io.open(bp, encoding='utf-8').read()
    chk('entry_worker@default' in braw,
        'build.ps1 显式构建 entry_worker@default（否则 .app 无 worker）')
    chk('assembleApp' in braw or 'entry_worker@default' in braw,
        'build.ps1 会组装 .app 或至少构建两个模块')

    # 源码层面的 exported 也必须为 true，别等打完包才发现 aa start 起不来
    wmj = os.path.join(ROOT, 'entry_worker', 'src', 'main', 'module.json5')
    wraw = io.open(wmj, encoding='utf-8').read()
    # 先剥掉 // 注释：module.json5 里 name 和 exported 之间隔着好几行中文注释，
    # 直接按距离匹配会漏（这里踩过一次）。
    wclean = '\n'.join(l.split('//')[0] for l in wraw.splitlines())
    m = _re.search(r'"name"\s*:\s*"WorkerAbility"[\s\S]{0,2000}?"exported"\s*:\s*(true|false)', wclean)
    chk(m is not None and m.group(1) == 'true',
        'entry_worker 源码 WorkerAbility exported=%s' % (m.group(1) if m else '未声明'))
except Exception as e:
    chk(False, '源码结构校验异常：%s' % e)

print()
if fails:
    print('RESULT: %d FAILURE(S)' % len(fails))
    for f in fails:
        print('  - ' + f)
    sys.exit(1)
print('RESULT: ALL CHECKS PASSED')
