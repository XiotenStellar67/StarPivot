package moe.shizuku.privileged.api

import android.content.Context
import android.os.ParcelFileDescriptor
import android.os.RemoteException
import moe.shizuku.server.IRemoteProcess
import org.json.JSONObject
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.nio.charset.StandardCharsets

/**
 * L2 骨架的 IRemoteProcess 实现：用本地管道 + 后台线程把 StarPivot 的 /v1/shell 结果
 * 包装成「可读的进程输出」。
 *
 * 能做到：getInputStream / getErrorStream / waitFor / exitValue / alive。
 * 做不到：真正的流式输出（命令跑完才一次性写出）、stdin（写入被丢弃）、PTY、信号。
 * 输出上限 32 KB，超出截断。
 */
class RemoteProcess(ctx: Context, cmdline: String) : IRemoteProcess.Stub() {
    private val stdoutPipe: Array<ParcelFileDescriptor>
    private val stderrPipe: Array<ParcelFileDescriptor>
    private val stdinPipe: Array<ParcelFileDescriptor>
    private val worker: Thread

    @Volatile
    private var exitCode: Int = RUNNING

    @Volatile
    private var destroyed: Boolean = false

    init {
        try {
            stdoutPipe = ParcelFileDescriptor.createPipe()
            stderrPipe = ParcelFileDescriptor.createPipe()
            stdinPipe = ParcelFileDescriptor.createPipe()
        } catch (e: IOException) {
            throw RemoteException("createPipe failed: $e")
        }
        // stdin：客户端写入的内容直接丢弃（不支持交互）
        val drain = Thread({
            try {
                val input = ParcelFileDescriptor.AutoCloseInputStream(stdinPipe[0])
                val buf = ByteArray(1024)
                while (input.read(buf) >= 0) {
                }
                input.close()
            } catch (ignored: Exception) {
            }
        }, "stub-stdin-drain")
        drain.isDaemon = true
        drain.start()

        val app = ctx.applicationContext
        worker = Thread({
            var out = ""
            var err = ""
            var code = -1
            try {
                val resp = StubHttp.post(app, "/v1/shell",
                        "{\"cmd\":" + JSONObject.quote(cmdline) + "}")
                val o = JSONObject(resp)
                if (o.optBoolean("ok", false)) {
                    code = o.optInt("code", 0)
                    out = o.optString("out", "")
                    err = o.optString("err", "")
                } else {
                    err = o.optString("error", "E_UNSUPPORTED")
                }
            } catch (e: Exception) {
                err = "E_STARPIVOT_DOWN: " + e.message
            }
            try {
                writeCapped(stdoutPipe[1], out)
            } catch (ignored: Exception) {
            }
            try {
                writeCapped(stderrPipe[1], err)
            } catch (ignored: Exception) {
            }
            exitCode = code
        }, "stub-remote-proc")
        worker.isDaemon = true
        worker.start()
    }

    override fun getOutputStream(): ParcelFileDescriptor = stdinPipe[1]

    override fun getInputStream(): ParcelFileDescriptor = stdoutPipe[0]

    override fun getErrorStream(): ParcelFileDescriptor = stderrPipe[0]

    override fun waitFor(): Int {
        try {
            worker.join()
        } catch (ignored: InterruptedException) {
            Thread.currentThread().interrupt()
        }
        return exitCode
    }

    override fun exitValue(): Int = exitCode

    override fun destroy() {
        destroyed = true
        worker.interrupt()
        try {
            stdoutPipe[1].close()
        } catch (ignored: Exception) {
        }
        try {
            stderrPipe[1].close()
        } catch (ignored: Exception) {
        }
    }

    override fun alive(): Boolean = !destroyed && worker.isAlive

    override fun waitForTimeout(timeout: Long, unit: String?): Boolean {
        var ms = timeout
        if ("seconds" == unit) {
            ms = timeout * 1000L
        } else if ("minutes" == unit) {
            ms = timeout * 60_000L
        }
        try {
            worker.join(ms)
        } catch (ignored: InterruptedException) {
            Thread.currentThread().interrupt()
        }
        return !worker.isAlive
    }

    companion object {
        const val RUNNING = -1
        private const val MAX_BYTES = 32 * 1024

        @Throws(IOException::class)
        private fun writeCapped(pfd: ParcelFileDescriptor, text: String) {
            val data = text.toByteArray(StandardCharsets.UTF_8)
            val n = minOf(data.size, MAX_BYTES)
            val os: OutputStream = ParcelFileDescriptor.AutoCloseOutputStream(pfd)
            os.write(data, 0, n)
            os.close()
        }
    }
}
