package moe.shizuku.privileged.api

import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.os.IBinder
import android.os.RemoteException
import moe.shizuku.server.IShizukuApplication
import moe.shizuku.server.IShizukuService
import moe.shizuku.server.IShizukuServiceConnection
import moe.shizuku.server.IRemoteProcess

/**
 * L2 骨架：扮演 Shizuku 管理器侧的 IShizukuService binder。
 *
 * 已接上的能力：getVersion / getUid / checkPermission / checkSelfPermission。
 * 明确不装的：newProcess 返回 null（IRemoteProcess 的流式接口要跨 binder 传 fd，未实现），
 * BinderWrapper/transactRemote 类调用一律没有真实语义。
 */
class StubService(c: Context) : IShizukuService.Stub() {
    private val ctx: Context = c.applicationContext

    override fun getVersion(): Int = API_VERSION

    override fun getUid(): Int = StubHttp.uid(ctx)

    override fun checkPermission(permission: String?): Int = 0

    override fun newProcess(cmd: Array<String>?, env: Array<String>?, dir: String?): IRemoteProcess? {
        if (cmd == null || cmd.isEmpty()) {
            return null
        }
        val sb = StringBuilder()
        if (env != null && env.isNotEmpty()) {
            sb.append("env")
            for (e in env) {
                sb.append(' ').append(shellQuote(e))
            }
            sb.append(' ')
        }
        for (i in cmd.indices) {
            if (i > 0) {
                sb.append(' ')
            }
            sb.append(shellQuote(cmd[i]))
        }
        var line = sb.toString()
        if (!dir.isNullOrEmpty()) {
            line = "cd " + shellQuote(dir) + " && " + line
        }
        return RemoteProcess(ctx, line)
    }

    override fun getSELinuxContext(): String = "u:r:sh:s0"

    override fun getSystemProperty(name: String?, defaultValue: String?): String? = defaultValue

    override fun setSystemProperty(name: String?, value: String?) {
    }

    override fun addUserService(conn: IShizukuServiceConnection?, args: Bundle?): Int = 0

    override fun removeUserService(conn: IShizukuServiceConnection?, args: Bundle?): Int = 0

    override fun requestPermission(requestCode: Int) {
    }

    override fun checkSelfPermission(): Boolean = true

    override fun shouldShowRequestPermissionRationale(): Boolean = false

    override fun attachApplication(application: IShizukuApplication?, args: Bundle?) {
    }

    override fun exit() {
    }

    override fun attachUserService(binder: IBinder?, options: Bundle?) {
    }

    override fun dispatchPackageChanged(intent: Intent?) {
    }

    override fun isHidden(uid: Int): Boolean = false

    override fun dispatchPermissionConfirmationResult(requestUid: Int, requestPid: Int,
                                                      requestCode: Int, data: Bundle?) {
    }

    override fun getFlagsForUid(uid: Int, mask: Int): Int = 0

    override fun updateFlagsForUid(uid: Int, mask: Int, value: Int) {
    }

    companion object {
        /** Shizuku API 版本号，客户端只做兼容判断 */
        const val API_VERSION = 13

        private val SAFE = Regex("[A-Za-z0-9_\\-./:=]+")

        private fun shellQuote(s: String?): String {
            if (s.isNullOrEmpty()) {
                return "''"
            }
            if (SAFE.matches(s)) {
                return s
            }
            return "'" + s.replace("'", "'\\''") + "'"
        }
    }
}
