import org.gradle.api.initialization.resolve.RepositoriesMode

pluginManagement {
    val flutterSdkPath =
        run {
            val properties = java.util.Properties()
            file("local.properties").inputStream().use { properties.load(it) }
            val raw = properties.getProperty("flutter.sdk")
            require(raw != null) { "flutter.sdk not set in local.properties" }
            // local.properties 由 Flutter 以 UTF-8 写入 SDK 真实路径；java.util.Properties 按 ISO-8859-1 读取，
            // 中文目录（C:\临时文件\...）会变成问号导致 includeBuild 找不到目录。
            // 因此：raw 为纯 ASCII 且目录存在时直接使用，否则回退到 ASCII 软链接 C:/dev/flutter/flutter。
            val asciiMirror = "C:/dev/flutter/flutter"
            val resolved =
                if (raw!!.all { it.code in 32..126 } && java.io.File(raw).isDirectory) raw else asciiMirror
            require(java.io.File("$resolved/packages/flutter_tools/gradle").isDirectory) {
                "Flutter SDK 路径无效：$resolved"
            }
            resolved
        }

    includeBuild("$flutterSdkPath/packages/flutter_tools/gradle")

    repositories {
        maven("https://maven.aliyun.com/repository/google")
        maven("https://dl.google.com/dl/android/maven2")
        maven("https://maven.aliyun.com/repository/central")
        maven("https://maven.aliyun.com/repository/gradle-plugin")
        maven("https://storage.googleapis.com/download.flutter.io")
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}

dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.PREFER_SETTINGS)
    repositories {
        maven("https://maven.aliyun.com/repository/google")
        maven("https://dl.google.com/dl/android/maven2")
        maven("https://maven.aliyun.com/repository/central")
        maven("https://maven.aliyun.com/repository/gradle-plugin")
        maven("https://storage.googleapis.com/download.flutter.io")
        google()
        mavenCentral()
    }
}

plugins {
    id("dev.flutter.flutter-plugin-loader") version "1.0.0"
    id("com.android.application") version "9.1.0" apply false
    id("org.jetbrains.kotlin.android") version "2.4.0" apply false
}

include(":app")
