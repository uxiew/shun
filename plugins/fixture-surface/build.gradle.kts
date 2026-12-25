// SPDX-License-Identifier: Apache-2.0
// AIDL v1.1 内嵌远程桌面画面伴生插件参考骨架（ADR-16 §2.2.3 & §6 RDESK-4）。
//
// 本模块仅依赖 Apache-2.0 的 `:provider-sdk` 与 Android SDK，零第三方重型/传染性代码，
// 作为独立进程/独立 APK 伴生包（如隔离发布的 `shun.rustdesk.surface`）的标准契约骨架与端到端测试夹具。
plugins {
    id("com.android.application")
}
apply(from = "../signing.gradle.kts")

val hostSha256 = (findProperty("hostSha256") as String?)?.lowercase()?.replace(":", "")
    ?: throw GradleException("缺 -PhostSha256：插件必须知道信任哪张宿主证书")
val hostPackage = (findProperty("hostPackage") as String?) ?: "top.xdwa.shun"
val appId = (findProperty("surfaceAppId") as String?) ?: "example.shun.fixture.surface"
val pluginId = (findProperty("pluginId") as String?) ?: "shun.rustdesk.surface"
val descriptorVersion = (findProperty("descriptorVersion") as String?) ?: "0.1.0"
val fixtureVersionCode = ((findProperty("versionCode") as String?) ?: "1").toInt()

@Suppress("UNCHECKED_CAST")
val signing = extra["shunSigning"] as List<String>

val generatedRes = layout.buildDirectory.dir("generated/shun-res/$appId").get().asFile
generatedRes.resolve("raw").mkdirs()
generatedRes.resolve("raw/shun_plugin.json").writeText(
    """
    {
      "schemaVersion": 1,
      "pluginId": "$pluginId",
      "displayName": "Remote Desktop Surface Companion Skeleton",
      "version": "$descriptorVersion",
      "apiMajor": 1,
      "apiMinor": 1,
      "deployment": "android-service",
      "capabilities": ["remote-desktop-surface"],
      "supportedRoutes": ["host-tunnel"],
      "platforms": ["android"],
      "permissions": [
        "own-session-input-output",
        "own-session-ephemeral-secret"
      ],
      "packageName": "$appId",
      "serviceClass": "example.shun.fixture.surface.SurfaceCompanionProviderService",
      "license": "Apache-2.0"
    }
    """.trimIndent(),
)

android {
    namespace = "example.shun.fixture.surface"
    compileSdk = 36

    defaultConfig {
        applicationId = appId
        minSdk = 24
        targetSdk = 36
        versionCode = fixtureVersionCode
        versionName = descriptorVersion
        resValue("string", "shun_trusted_host_package", hostPackage)
        manifestPlaceholders["hostPackage"] = hostPackage
        resValue("string", "shun_trusted_host_sha256", hostSha256)
    }

    signingConfigs {
        create("fixture") {
            storeFile = file(signing[0])
            storePassword = signing[1]
            keyAlias = signing[2]
            keyPassword = signing[3]
        }
    }

    buildTypes {
        getByName("release") {
            isMinifyEnabled = false
            isDebuggable = true
            signingConfig = signingConfigs.getByName("fixture")
        }
    }

    buildFeatures {
        resValues = true
    }

    sourceSets.getByName("main").res.srcDir(generatedRes)

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}

dependencies {
    implementation(project(":provider-sdk"))
}
