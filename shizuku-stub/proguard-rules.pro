# R8 裁剪规则：保留清单/反射会碰到的类；先不混淆，避免清单/反射名对不上
-dontobfuscate
-keep class moe.shizuku.privileged.api.StubActivity { *; }
-keep class moe.shizuku.privileged.api.StubProvider { *; }
-keep class moe.shizuku.privileged.api.StubService { *; }
-keep class moe.shizuku.server.** { *; }
-keep class kotlin.Metadata { *; }
-dontwarn kotlin.**
-dontwarn moe.shizuku.**
