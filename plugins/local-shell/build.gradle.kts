// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 xwfe

// 本地 Shell 终端插件（R47）：独立 APK、独立 UID、零网络与外部存储权限，在插件自身沙箱目录内起 /system/bin/sh 并接 PTY。
// 主 App 不加任何 exec 能力，经 X12 通用终端插件契约（PROVIDER_V1 + socketpair）接入。
//
// 参数：
//   -PhostSha256=<宿主签名证书 SHA-256>   必填，插件只接受这张证书签的宿主（多张可用逗号分隔）
//   -PhostPackage=<宿主包名>             默认正式包 top.xdwa.shun；调试宿主是 top.xdwa.shun.debug
//   -PsignWith=author|impostor|androidDebug  见 ../signing.gradle.kts
plugins {
    id("com.android.application")
}
apply(from = "../signing.gradle.kts")

val hostSha256 = (findProperty("hostSha256") as String?)
    ?.split(",")
    ?.map { it.trim().lowercase().replace(":", "") }
    ?.filter { it.isNotEmpty() }
    ?.also { list ->
        if (list.any { !Regex("^[0-9a-f]{64}$").matches(it) }) {
            throw GradleException("-PhostSha256 格式不对：每张证书须为 64 位十六进制 SHA-256")
        }
    }
    ?.takeIf { it.isNotEmpty() }
    ?.joinToString(",")
    ?: throw GradleException("缺 -PhostSha256：插件必须知道信任哪张宿主证书")
val hostPackage = (findProperty("hostPackage") as String?) ?: "top.xdwa.shun"
@Suppress("UNCHECKED_CAST")
val signing = extra["shunSigning"] as List<String>
val appId = "top.xdwa.shun.localshell"
val pluginVersion = "0.1.0"

android {
    namespace = appId
    compileSdk = 36
    ndkVersion = "28.2.13676358"

    defaultConfig {
        applicationId = appId
        minSdk = 24
        targetSdk = 36
        versionCode = 1
        versionName = pluginVersion
        resValue("string", "shun_trusted_host_package", hostPackage)
        manifestPlaceholders["hostPackage"] = hostPackage
        resValue("string", "shun_trusted_host_sha256", hostSha256)
        ndk { abiFilters += "arm64-v8a" }
    }

    externalNativeBuild {
        cmake {
            path = file("src/main/cpp/CMakeLists.txt")
            version = "3.22.1"
        }
    }

    signingConfigs {
        create("plugin") {
            storeFile = file(signing[0])
            storePassword = signing[1]
            keyAlias = signing[2]
            keyPassword = signing[3]
        }
    }

    buildTypes {
        getByName("release") {
            isMinifyEnabled = false
            // 验收阶段允许 run-as 核查沙箱目录与进程 fd 表，不暴露给其他 App。
            isDebuggable = true
            signingConfig = signingConfigs.getByName("plugin")
        }
        getByName("debug") {
            signingConfig = signingConfigs.getByName("plugin")
        }
    }

    buildFeatures {
        resValues = true
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}

dependencies {
    implementation(project(":provider-sdk"))
    testImplementation("junit:junit:4.12")
}
