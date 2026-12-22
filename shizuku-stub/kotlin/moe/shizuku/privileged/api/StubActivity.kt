package moe.shizuku.privileged.api

import android.app.Activity
import android.content.ClipData
import android.content.Intent
import android.content.ClipboardManager
import android.content.ContentValues
import android.content.Context
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.RouteInfo
import android.net.Uri
import android.os.Bundle
import android.os.Environment
import android.provider.Settings
import android.provider.MediaStore
import android.text.InputType
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import java.io.OutputStream
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.Socket
import java.net.URI
import java.util.Collections
import moe.shizuku.server.IShizukuService

/** 存根说明页：不是真 Shizuku；同时提供地址/令牌配置、通道探测与 binder 自测。 */
class StubActivity : Activity() {
    private lateinit var status: TextView

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val pad = (16 * resources.displayMetrics.density).toInt()

        val root = LinearLayout(this)
        root.orientation = LinearLayout.VERTICAL
        root.setPadding(pad, pad, pad, pad)

        val titleView = TextView(this).apply {
            text = "星枢 Shizuku 兼容模块"
            textSize = 20f
        }
        root.addView(titleView)

        root.addView(TextView(this).apply {
            text = getString(R.string.stub_note)
            textSize = 13f
            setPadding(0, pad, 0, 0)
        })

        root.addView(TextView(this).apply {
            text = "stubVersion=" + StubProvider.STUB_VERSION
            textSize = 12f
            setPadding(0, pad, 0, 0)
        })

        root.addView(TextView(this).apply {
            text = "StarPivot 地址"
            setPadding(0, pad, 0, 0)
        })

        val endpoint = EditText(this)
        endpoint.inputType = InputType.TYPE_TEXT_VARIATION_URI
        endpoint.setText(StubHttp.getEndpoint(this))
        root.addView(endpoint)

        root.addView(TextView(this).apply {
            text = "StarPivot 令牌"
            setPadding(0, pad / 2, 0, 0)
        })

        val token = EditText(this)
        token.inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD
        token.setText(StubHttp.getToken(this))
        root.addView(token)

        root.addView(Button(this).apply {
            text = "探测通道"
            setOnClickListener {
                status.text = "探测中…"
                val ep = endpoint.text.toString()
                Thread {
                    val r = probeChannels(ep)
                    runOnUiThread { status.text = r }
                }.start()
            }
        })

        root.addView(Button(this).apply {
            text = "网络诊断"
            setOnClickListener { status.text = networkDiag() }
        })

        root.addView(Button(this).apply {
            text = "推给测试客户端"
            setOnClickListener {
                status.text = "推送中…"
                Thread {
                    val r = pushToClient()
                    runOnUiThread { status.text = r }
                }.start()
            }
        })

        root.addView(Button(this).apply {
            text = "测 ping"
            setOnClickListener {
                status.text = "ping 中…"
                Thread {
                    val r = StubHttp.post(this@StubActivity, "/v1/ping", "{}")
                    runOnUiThread { status.text = r + "\n---\n" + StubHttp.lastDetail }
                }.start()
            }
        })

        root.addView(Button(this).apply {
            text = "Intent: https"
            setOnClickListener { status.text = openUri("https://example.com") }
        })

        root.addView(Button(this).apply {
            text = "Intent: store://"
            setOnClickListener { status.text = openUri("store://appgallery.huawei.com/app/C100000000") }
        })

        root.addView(Button(this).apply {
            text = "Intent: starpivot://"
            setOnClickListener { status.text = openUri("starpivot://probe?ts=" + System.currentTimeMillis()) }
        })

        root.addView(Button(this).apply {
            text = "读剪贴板"
            setOnClickListener { status.text = readClipboard() }
        })

        root.addView(Button(this).apply {
            text = "写剪贴板"
            setOnClickListener { status.text = writeClipboardProbe() }
        })

        root.addView(Button(this).apply {
            text = "端到端测试"
            setOnClickListener {
                status.text = "端到端测试中…"
                Thread { val r = e2eTest(); runOnUiThread { status.text = r } }.start()
            }
        })

        root.addView(Button(this).apply {
            text = "申请所有文件权限"
            setOnClickListener {
                status.text = if (Environment.isExternalStorageManager()) "已有所有文件权限" else requestAllFiles()
            }
        })

        root.addView(Button(this).apply {
            text = "本地执行 id"
            setOnClickListener {
                status.text = "执行中…"
                Thread { val r = localExec(); runOnUiThread { status.text = r } }.start()
            }
        })

        root.addView(Button(this).apply {
            text = "读宿主图片"
            setOnClickListener {
                status.text = "读图中…"
                Thread { val r = readHostPicture(); runOnUiThread { status.text = r } }.start()
            }
        })

        root.addView(Button(this).apply {
            text = "读命令文件"
            setOnClickListener { status.text = readCmdFile() }
        })

        root.addView(Button(this).apply {
            text = "共享目录探测"
            setOnClickListener {
                status.text = "探测中…"
                Thread { val r = probeStorage(); runOnUiThread { status.text = r } }.start()
            }
        })

        root.addView(Button(this).apply {
            text = "保存并自测"
            setOnClickListener {
                StubHttp.setEndpoint(this@StubActivity, endpoint.text.toString().trim())
                StubHttp.setToken(this@StubActivity, token.text.toString().trim())
                status.text = "自测中…"
                runSelfTest()
            }
        })

        status = TextView(this)
        status.textSize = 12f
        status.setPadding(0, pad, 0, 0)
        root.addView(status)

        root.setPadding(pad, pad, pad, pad * 2)
        val sv = ScrollView(this)
        sv.addView(root)
        // 生产界面：只保留「申请所有文件权限 / 保存并自测 / 状态」；长按标题 5 次切换开发者模式
        val keep = setOf("申请所有文件权限", "保存并自测")
        val devViews = ArrayList<android.view.View>()
        for (i in 0 until root.childCount) {
            val v = root.getChildAt(i)
            if (v is Button && (v.text as? String) !in keep) {
                devViews.add(v)
                v.visibility = android.view.View.GONE
            } else if (v is EditText) {
                devViews.add(v)
                v.visibility = android.view.View.GONE
            } else if (v is TextView && (v.text == "StarPivot 地址" || v.text == "StarPivot 令牌")) {
                devViews.add(v)
                v.visibility = android.view.View.GONE
            }
        }
        var debugMode = false
        var titleTaps = 0
        titleView.setOnClickListener {
            titleTaps++
            if (titleTaps >= 5) {
                titleTaps = 0
                debugMode = !debugMode
                for (v in devViews) {
                    v.visibility = if (debugMode) android.view.View.VISIBLE else android.view.View.GONE
                }
                status.text = if (debugMode) "开发者模式已开启" else "开发者模式已关闭"
            }
        }
        setContentView(sv)
        runSelfTest()
    }

    private fun cut(s: String?, n: Int): String {
        if (s == null) {
            return ""
        }
        val t = s.replace('\n', ' ').trim()
        return if (t.length <= n) t else t.substring(0, n) + "…"
    }

    /** 多通道探测：TCP/UDP 到网关候选、写 Downloads 文件、写剪贴板，结果汇总显示 */
    private fun probeChannels(endpoint: String): String {
        val sb = StringBuilder()
        val ts = System.currentTimeMillis().toString()
        var gateway = ""
        try {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            val n: Network? = cm.activeNetwork
            if (n != null) {
                val lp: LinkProperties? = cm.getLinkProperties(n)
                if (lp != null) {
                    for (r: RouteInfo in lp.routes) {
                        if (r.isDefaultRoute && r.gateway != null) {
                            gateway = r.gateway!!.hostAddress ?: ""
                        }
                    }
                }
            }
        } catch (t: Throwable) {
            sb.append("netinfo ERR ").append(t).append('\n')
        }
        val hosts = ArrayList<String>()
        if (gateway.isNotEmpty()) {
            hosts.add(gateway)
        }
        hosts.add("10.0.2.2")
        hosts.add("172.17.1.1")
        try {
            val u = URI.create(endpoint.trim())
            val h = u.host
            if (!h.isNullOrEmpty()) {
                hosts.add(h)
            }
        } catch (ignored: Throwable) {
        }
        sb.append("gateway=").append(gateway).append('\n')
        for (h in hosts) {
            sb.append("tcp ").append(h).append(":18791 ")
            try {
                Socket().use { s ->
                    s.connect(InetSocketAddress(h, 18791), 1500)
                }
                sb.append("OK\n")
            } catch (t: Throwable) {
                sb.append("FAIL ").append(t.javaClass.simpleName).append('\n')
            }
            sb.append("udp ").append(h).append(":18791 ")
            try {
                DatagramSocket().use { ds ->
                    val data = ("starpivot-probe-" + ts).toByteArray(Charsets.UTF_8)
                    ds.send(DatagramPacket(data, data.size, InetAddress.getByName(h), 18791))
                }
                sb.append("SENT\n")
            } catch (t: Throwable) {
                sb.append("FAIL ").append(t.javaClass.simpleName).append('\n')
            }
        }
        val fileName = "starpivot_probe_" + ts + ".txt"
        try {
            val cv = ContentValues()
            cv.put(MediaStore.Downloads.DISPLAY_NAME, fileName)
            cv.put(MediaStore.Downloads.MIME_TYPE, "text/plain")
            val uri = contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, cv)
            if (uri != null) {
                contentResolver.openOutputStream(uri)?.use { os: OutputStream ->
                    os.write(sb.toString().toByteArray(Charsets.UTF_8))
                    os.flush()
                }
                sb.append("file OK ").append(uri).append('\n')
            } else {
                sb.append("file FAIL uri=null\n")
            }
        } catch (t: Throwable) {
            sb.append("file FAIL ").append(t.javaClass.simpleName).append(' ').append(t.message).append('\n')
        }
        try {
            val cm2 = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
            cm2.setPrimaryClip(ClipData.newPlainText("starpivot", "starpivot-probe-" + ts))
            sb.append("clipboard SET\n")
        } catch (t: Throwable) {
            sb.append("clipboard FAIL ").append(t.javaClass.simpleName).append('\n')
        }
        return sb.toString()
    }

    private fun openUri(u: String): String {
        return try {
            val i = Intent(Intent.ACTION_VIEW, Uri.parse(u))
            startActivity(i)
            "started: " + u
        } catch (t: Throwable) {
            "ERR " + u + " : " + t.javaClass.simpleName + " " + t.message
        }
    }

    private fun readClipboard(): String {
        return try {
            val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
            val clip = cm.primaryClip
            if (clip == null || clip.itemCount == 0) "clipboard EMPTY" else "clipboard: " + clip.getItemAt(0).coerceToText(this)
        } catch (t: Throwable) {
            "clipboard ERR " + t
        }
    }

    private fun writeClipboardProbe(): String {
        return try {
            val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
            cm.setPrimaryClip(ClipData.newPlainText("starpivot", "starpivot-stub-" + System.currentTimeMillis()))
            "clipboard SET"
        } catch (t: Throwable) {
            "clipboard ERR " + t
        }
    }

    private fun e2eTest(): String {
        return try {
            val id = System.currentTimeMillis().toString()
            val uri = "starpivot://exec?cmd=" + Uri.encode("id") + "&id=" + id
            startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(uri)))
            val f = java.io.File("/sdcard/MyHarmonyOSDevice/Download/starpivot_res.json")
            val deadline = System.currentTimeMillis() + 30000
            while (System.currentTimeMillis() < deadline) {
                if (f.exists()) {
                    try {
                        val txt = f.readText()
                        if (txt.contains(id)) {
                            return ("E2E OK\n" + txt).take(600)
                        }
                    } catch (ignored: Throwable) {
                    }
                }
                Thread.sleep(200)
            }
            "E2E TIMEOUT（30s 内没读到含 id 的结果文件）"
        } catch (t: Throwable) {
            "E2E ERR " + t.javaClass.simpleName + " " + t.message
        }
    }

    private fun requestAllFiles(): String {
        return try {
            val i = Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION)
            i.data = Uri.parse("package:" + packageName)
            startActivity(i)
            "已打开“所有文件访问”设置，请手动允许"
        } catch (t: Throwable) {
            "打开设置失败: " + t.javaClass.simpleName + " " + t.message
        }
    }

    /** 直接在容器内执行 shell，确认容器进程的 uid/权限 */
    private fun localExec(): String {
        return try {
            val p = Runtime.getRuntime().exec(arrayOf("sh", "-c", "id; echo ---; ls / 2>&1 | head -20"))
            val out = p.inputStream.bufferedReader().readText()
            val err = p.errorStream.bufferedReader().readText()
            p.waitFor()
            ("OUT:\n" + out + "\nERR:\n" + err).take(800)
        } catch (t: Throwable) {
            "exec ERR " + t.javaClass.simpleName + " " + t.message
        }
    }

    /** 读 /sdcard/Pictures/oh_pictures 里宿主图片的前 16 字节，判断媒体库挂载是否可读 */
    private fun readHostPicture(): String {
        return try {
            val base = java.io.File("/sdcard/Pictures/oh_pictures")
            val dirs = base.listFiles()?.filter { it.isDirectory }?.take(5)
            if (dirs == null || dirs.isEmpty()) {
                return "no dirs under " + base.absolutePath
            }
            val sb = StringBuilder()
            for (d in dirs) {
                sb.append(d.name).append(": ")
                val f = d.listFiles()?.firstOrNull { it.isFile }
                if (f == null) {
                    sb.append("no file\n")
                    continue
                }
                sb.append(f.name).append(" size=").append(f.length()).append(" ")
                try {
                    val buf = ByteArray(16)
                    java.io.FileInputStream(f).use { it.read(buf) }
                    sb.append("readOK ").append(buf.joinToString(",")).append('\n')
                } catch (t: Throwable) {
                    sb.append("READ ERR ").append(t.javaClass.simpleName).append(' ').append(t.message).append('\n')
                }
            }
            sb.toString()
        } catch (t: Throwable) {
            "ERR " + t
        }
    }

    private fun readCmdFile(): String {
        return try {
            val f = java.io.File("/sdcard/MyHarmonyOSDevice/Download/starpivot_cmd.json")
            if (!f.exists()) {
                "cmd file NOT FOUND\n" + f.absolutePath
            } else {
                val len = f.length()
                val txt = try {
                    f.readText()
                } catch (t: Throwable) {
                    "READ ERR " + t.javaClass.simpleName + " " + t.message
                }
                ("cmd FOUND size=" + len + "\n" + txt).take(400)
            }
        } catch (t: Throwable) {
            "readCmdFile ERR " + t.javaClass.simpleName + " " + t.message
        }
    }

    /** 列出容器可见的共享目录，并往 App 外部目录写一个探针文件 */
    private fun probeStorage(): String {
        val sb = StringBuilder()
        val ts = System.currentTimeMillis()
        val dirs = listOf(
            "/sdcard",
            "/sdcard/Download",
            "/sdcard/MyHarmonyOSDevice",
            "/sdcard/MyHarmonyOSDevice/Download",
            "/sdcard/Pictures/oh_pictures"
        )
        for (d in dirs) {
            sb.append("== ").append(d).append('\n')
            try {
                val f = java.io.File(d)
                sb.append("exists=").append(f.exists()).append(" canRead=").append(f.canRead()).append('\n')
                val list = f.listFiles()
                if (list == null) {
                    sb.append("list=null\n")
                } else {
                    sb.append("count=").append(list.size).append('\n')
                    for (c in list.take(8)) {
                        sb.append("  ").append(c.name).append(if (c.isDirectory) "/" else "").append('\n')
                    }
                }
            } catch (t: Throwable) {
                sb.append("ERR ").append(t).append('\n')
            }
        }
        try {
            val ext = getExternalFilesDir(null)
            if (ext != null) {
                val f = java.io.File(ext, "starpivot-ext-" + ts + ".txt")
                f.writeText(sb.toString())
                sb.append("wrote ").append(f.absolutePath).append('\n')
            } else {
                sb.append("extDir=null\n")
            }
        } catch (t: Throwable) {
            sb.append("write ERR ").append(t).append('\n')
        }
        return sb.toString()
    }

    /** 打印容器内的网络事实：接口、地址、路由、DNS、http 代理 */
    private fun networkDiag(): String {
        val sb = StringBuilder()
        try {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            val n: Network? = cm.activeNetwork
            sb.append("activeNetwork=").append(n).append('\n')
            if (n != null) {
                val lp: LinkProperties? = cm.getLinkProperties(n)
                if (lp != null) {
                    sb.append("iface=").append(lp.interfaceName).append('\n')
                    sb.append("addrs=").append(lp.linkAddresses).append('\n')
                    for (r: RouteInfo in lp.routes) {
                        sb.append("route=").append(r).append('\n')
                    }
                    sb.append("dns=").append(lp.dnsServers).append('\n')
                    sb.append("httpProxy=").append(lp.httpProxy).append('\n')
                }
            }
            for (ni in Collections.list(NetworkInterface.getNetworkInterfaces())) {
                sb.append("ni ").append(ni.name).append(" up=").append(ni.isUp).append('\n')
                for (a in Collections.list(ni.inetAddresses)) {
                    sb.append("  addr=").append(a.hostAddress).append('\n')
                }
            }
        } catch (t: Throwable) {
            sb.append("ERR ").append(t).append('\n')
        }
        return sb.toString()
    }

    /** 尝试把 binder 推进测试客户端的 provider，用来判定容器里有没有 INTERACT_ACROSS_USERS_FULL 级特权 */
    private fun pushToClient(): String {
        return try {
            val extras = Bundle()
            extras.putBinder(ClientPushExtras.BINDER_KEY, StubService(this))
            val out = contentResolver.call(
                Uri.parse("content://com.banxing.shizukutest.shizuku"), "sendBinder", null, extras)
            val ok = out != null && out.getBoolean("hasBinder")
            if (ok) "推送成功：测试客户端已收到 binder" else "推送失败：客户端没收到 binder"
        } catch (e: SecurityException) {
            "推送被拒（SecurityException）：缺 INTERACT_ACROSS_USERS_FULL 级特权\n" + e.message
        } catch (e: Exception) {
            "推送异常: " + e.javaClass.simpleName + "\n" + e.message
        }
    }

    private fun runSelfTest() {
        Thread {
            val r = selfTest()
            runOnUiThread { status.text = r }
        }.start()
    }

    private fun selfTest(): String {
        return try {
            val b = contentResolver.call(
                Uri.parse("content://" + StubProvider.AUTHORITY), StubProvider.METHOD_GET_BINDER, null, null)
            val binder = b?.getBinder(StubProvider.BINDER_KEY)
            if (binder == null) {
                return "binder 自测失败：provider 没返回 binder"
            }
            val svc = IShizukuService.Stub.asInterface(binder)
            val version = svc.version
            val probe = StubHttp.post(this, "/v1/ping", "{}")
            val uid = svc.uid
            val perm = svc.checkSelfPermission()
            "binder 自测\nversion=" + version + "\nuid=" + uid + "\nselfPermission=" + perm +
                "\n---\nping: " + cut(probe, 120) +
                "\nshell: " + cut(StubHttp.lastDetail, 120) +
                "\n（地址：" + StubHttp.getEndpoint(this) + "）"
        } catch (e: Exception) {
            "binder 自测异常: " + e
        }
    }
}
