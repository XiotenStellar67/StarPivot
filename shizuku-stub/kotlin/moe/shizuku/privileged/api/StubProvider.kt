package moe.shizuku.privileged.api

import android.content.ContentProvider
import android.content.ContentValues
import android.database.Cursor
import android.net.Uri
import android.os.Binder
import android.os.Bundle
import android.os.Process

/**
 * L1/L2 存根 provider。
 *
 * - stubVersion / caps：最小可探测面（L1）。
 * - getBinder：返回一个 IShizukuService 骨架 binder（L2 骨架，仅同应用内可用）。
 *
 * 真 Shizuku 的 binder 是由管理器「推」进客户端自己的 ${applicationId}.shizuku provider 的；
 * 存根没有容器特权，推不进去，所以这里只做「可拉取」的演示路径。
 */
class StubProvider : ContentProvider() {
    override fun onCreate(): Boolean = true

    override fun call(method: String, arg: String?, extras: Bundle?): Bundle {
        val out = Bundle()
        out.putString("stub", STUB_VERSION)
        out.putBoolean("isRealShizuku", false)
        if (METHOD_CAPS == method) {
            out.putString("caps", "package-name-only,service-binder-skeleton")
        }
        if (METHOD_GET_BINDER == method) {
            if (!isTrustedCaller()) {
                // 第二道防线：即使 provider 权限被绕过，也不把 binder 交给白名单外调用方。
                out.putBoolean("denied", true)
                out.putString("error", "E_CALLER_NOT_ALLOWED")
            } else {
                val ctx = context
                if (ctx != null) {
                    out.putBinder(BINDER_KEY, StubService(ctx))
                }
            }
        }
        return out
    }

    /**
     * 只允许同应用（App 内自测）以及显式白名单里的同签名应用取 binder。
     * provider 已在 manifest 上挂 signature 级权限；这里是调用方 UID 的第二道校验。
     */
    private fun isTrustedCaller(): Boolean {
        val ctx = context ?: return false
        val callerUid = Binder.getCallingUid()
        if (callerUid == Process.myUid()) {
            return true
        }
        val packages = ctx.packageManager.getPackagesForUid(callerUid) ?: return false
        return packages.any { TRUSTED_CALLERS.contains(it) }
    }

    override fun query(uri: Uri, projection: Array<String>?, selection: String?,
                       selectionArgs: Array<String>?, sortOrder: String?): Cursor? = null

    override fun getType(uri: Uri): String? = null

    override fun insert(uri: Uri, values: ContentValues?): Uri? = null

    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<String>?): Int = 0

    override fun update(uri: Uri, values: ContentValues?, selection: String?,
                        selectionArgs: Array<String>?): Int = 0

    companion object {
        const val STUB_VERSION = "0.2.0-l2-skeleton"
        const val METHOD_VERSION = "stubVersion"
        const val METHOD_CAPS = "stubCaps"
        const val METHOD_GET_BINDER = "getBinder"
        const val BINDER_KEY = "binder"
        const val AUTHORITY = "moe.shizuku.privileged.api.stub"
        const val PERMISSION = "moe.shizuku.privileged.api.permission.BIND_STUB"

        /**
         * 白名单只在“同签名”前提下才可能生效（manifest 是 signature 权限）。
         * com.banxing.shizukutest 用于实验：如要让它真正取到 binder，必须与存根用同一 keystore 签名。
         */
        private val TRUSTED_CALLERS = setOf(
            "moe.shizuku.privileged.api",
            "com.banxing.shizukutest"
        )
    }
}
