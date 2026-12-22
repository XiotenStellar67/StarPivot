package moe.shizuku.privileged.api

import android.content.Context
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.URL

/**
 * 存根到 StarPivot 的最小 HTTP 客户端：只发 POST，带 X-StarPivot-Token，超时兜底。
 * 地址与令牌存在存根自己的 SharedPreferences（默认 127.0.0.1:18790、空令牌）。
 */
object StubHttp {
    const val PREFS = "stub"
    const val DEFAULT_ENDPOINT = "http://127.0.0.1:18790"

    /** 最近一次请求的结果摘要（给界面显示，便于区分「网络不通」和「令牌不对」） */
    @Volatile
    var lastDetail: String = "（还没发过请求）"

    private fun prefs(c: Context) = c.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    fun getEndpoint(c: Context): String =
        prefs(c).getString("endpoint", DEFAULT_ENDPOINT) ?: DEFAULT_ENDPOINT

    fun setEndpoint(c: Context, v: String) {
        prefs(c).edit().putString("endpoint", v).apply()
    }

    fun getToken(c: Context): String = prefs(c).getString("token", "") ?: ""

    fun setToken(c: Context, v: String) {
        prefs(c).edit().putString("token", v).apply()
    }

    /** 同步 POST，返回响应文本；失败返回 {"ok":false,...} 结构，不抛异常 */
    fun post(c: Context, path: String, body: String): String {
        var conn: HttpURLConnection? = null
        return try {
            val u = URL(getEndpoint(c) + path)
            conn = u.openConnection() as HttpURLConnection
            conn.connectTimeout = 3000
            conn.readTimeout = 35000
            conn.requestMethod = "POST"
            conn.doOutput = true
            conn.setRequestProperty("Content-Type", "application/json")
            val token = getToken(c)
            if (token.isNotEmpty()) {
                conn.setRequestProperty("X-StarPivot-Token", token)
            }
            val os = conn.outputStream
            os.write(body.toByteArray(Charsets.UTF_8))
            os.close()
            val code = conn.responseCode
            lastDetail = "HTTP " + code + " @ " + getEndpoint(c)
            val input = if (code >= 400) conn.errorStream else conn.inputStream
            val bos = ByteArrayOutputStream()
            if (input != null) {
                val buf = ByteArray(4096)
                var n: Int
                while (input.read(buf).also { n = it } > 0) {
                    bos.write(buf, 0, n)
                }
                input.close()
            }
            String(bos.toByteArray(), Charsets.UTF_8)
        } catch (e: Exception) {
            lastDetail = "EX " + e.javaClass.simpleName + ": " + e.message
            try {
                JSONObject()
                    .put("ok", false)
                    .put("error", "E_STARPIVOT_DOWN")
                    .put("detail", e.message ?: e.toString())
                    .toString()
            } catch (ignored: Exception) {
                "{\"ok\":false,\"error\":\"E_STARPIVOT_DOWN\"}"
            }
        } finally {
            conn?.disconnect()
        }
    }

    /** 通过 `id` 解析 uid；星枢回包可能带残留字符，所以找 uid= 而不是裸数字 */
    fun uid(c: Context): Int {
        val r = post(c, "/v1/shell", "{\"cmd\":\"id\"}")
        val i = r.indexOf("uid=")
        if (i < 0) {
            return -1
        }
        var j = i + 4
        var n = 0
        var any = false
        while (j < r.length) {
            val ch = r[j]
            if (ch in '0'..'9') {
                n = n * 10 + (ch - '0')
                any = true
                j++
            } else {
                break
            }
        }
        return if (any) n else -1
    }
}
