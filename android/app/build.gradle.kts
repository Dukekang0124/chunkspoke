import java.io.FileInputStream
import java.util.Base64
import java.util.Properties
import org.gradle.api.GradleException

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// V18-1：发版签名固化。密钥实体在 secret/android/（不入库），
// 证书与线上包一致（SHA-256 3244b4f8…7465），换构建机也不影响 OTA；
// 无 key.properties 时回落 debug，保证无密钥环境的常规开发不受阻。
val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("key.properties")
val hasReleaseKey = keystorePropertiesFile.exists()
if (hasReleaseKey) {
    FileInputStream(keystorePropertiesFile).use { keystoreProperties.load(it) }
}

// dev 内部测试包使用独立证书（与正式包不同签名 → 可并存安装）。
val devKeystoreProperties = Properties()
val devKeystorePropertiesFile = rootProject.file("key.properties.dev")
val hasDevKey = devKeystorePropertiesFile.exists()
if (hasDevKey) {
    FileInputStream(devKeystorePropertiesFile).use { devKeystoreProperties.load(it) }
}

android {
    namespace = "com.chunkspoke.app"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
        // flutter_local_notifications 需要（java.time 等 API 在 minSdk 24 上脱糖）。
        isCoreLibraryDesugaringEnabled = true
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.chunkspoke.app"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = 24
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (hasReleaseKey) {
            create("release") {
                keyAlias = keystoreProperties["keyAlias"] as String
                keyPassword = keystoreProperties["keyPassword"] as String
                storeFile = file(keystoreProperties["storeFile"] as String)
                storePassword = keystoreProperties["storePassword"] as String
            }
        }
        if (hasDevKey) {
            create("devRelease") {
                keyAlias = devKeystoreProperties["keyAlias"] as String
                keyPassword = devKeystoreProperties["keyPassword"] as String
                storeFile = file(devKeystoreProperties["storeFile"] as String)
                storePassword = devKeystoreProperties["storePassword"] as String
            }
        }
    }

    flavorDimensions += "env"
    productFlavors {
        // 内部测试包：com.chunkspoke.app.dev，应用名「ChunkSpoke 测试」，
        // 独立签名 → 与正式包并存；数据沙箱也按 applicationId 天然隔离。
        create("dev") {
            dimension = "env"
            applicationIdSuffix = ".dev"
            versionNameSuffix = "-dev"
            signingConfig = if (hasDevKey) {
                signingConfigs.getByName("devRelease")
            } else {
                signingConfigs.getByName("debug")
            }
        }
        // 正式包：包名/版本/签名与改造前完全一致（versionName 不加后缀）。
        create("prod") {
            dimension = "env"
            signingConfig = if (hasReleaseKey) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
        }
    }

    buildTypes {
        // 签名由 flavor 决定（dev=独立证书，prod=原固化证书），
        // buildType 不再覆盖，避免 dev 沿用正式签名。
        release {
        }
    }

    packaging {
        jniLibs {
            // Vosk 的 libvosk.so 依赖 libc++_shared.so，需随包内置（否则 release 启动期 dlopen 失败崩溃）。
            pickFirsts += setOf("**/libc++_shared.so")
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
}

// 构建期硬闸：prod release 只要带了 CS_TEST_UNLOCK 就拒绝构建。
// Dart 侧 AppEnvConfig 还有第二道（prod 恒 false），两道都不可绕过。
gradle.taskGraph.whenReady {
    val prodRelease = allTasks.any {
        it.name == "assembleProdRelease" || it.name == "bundleProdRelease"
    }
    if (!prodRelease) return@whenReady
    val raw = project.findProperty("dart-defines")?.toString().orEmpty()
    if (raw.isBlank()) return@whenReady
    val defines = raw.split(",").mapNotNull { encoded ->
        try {
            String(Base64.getDecoder().decode(encoded))
        } catch (_: Exception) {
            null
        }
    }
    if (defines.any { it.trim().startsWith("CS_TEST_UNLOCK") }) {
        throw GradleException(
            "prod 构建禁止 CS_TEST_UNLOCK（测试解锁只允许 dev flavor）。" +
                "请去掉 --dart-define=CS_TEST_UNLOCK 或改用 --flavor dev。"
        )
    }
    // V1/V3 开发测试音色能力：与 CS_TEST_UNLOCK 同款硬闸。
    // Dart 侧 AppEnvConfig.devVoiceTestEnabled 已保证 prod 恒 false，
    // 这里再挡一次「prod release 试图把 dev 音色权限带进正式包」。
    if (defines.any { it.trim().startsWith("CS_DEV_VOICE") }) {
        throw GradleException(
            "prod 构建禁止 CS_DEV_VOICE（开发测试音色能力只允许 dev flavor）。" +
                "请去掉 --dart-define=CS_DEV_VOICE 或改用 --flavor dev。"
        )
    }
    // R-1 / P-1：正式 Release 不允许把编译期环境切成 dev，也不允许重复的 APP_ENV。
    // Flutter 的 dartDefines 保序且不去重；Gradle 侧无论 firstOrNull 还是 lastOrNull，
    // 都可能与 Dart String.fromEnvironment（重复时取最后一个）判断不一致。
    // 因此 fail-closed：收集全部 APP_ENV= 值，>1 个一律拒绝，不看顺序、不取首/尾；
    // 唯一值才按与 parseAppEnv 等价的规则（trim + lowercase == dev）判定，
    // 缺省 / 空值 / 未知值一律放行，与 Dart 实际行为一致。
    val appEnvValues = defines
        .map { it.trim() }
        .filter { it.startsWith("APP_ENV=") }
        .map { it.substringAfter('=').trim().lowercase() }
    if (appEnvValues.size > 1) {
        throw GradleException(
            "prod 构建禁止重复的 APP_ENV 定义（共 ${appEnvValues.size} 个：" +
                "${appEnvValues.joinToString()}）。" +
                "Gradle 与 Dart 对重复 --dart-define 的取值语义不一致，" +
                "请只保留一个 APP_ENV 定义，或改用 --flavor dev。"
        )
    }
    if (appEnvValues.singleOrNull() == "dev") {
        throw GradleException(
            "prod 构建禁止 APP_ENV=dev（正式包必须是 prod 环境）。" +
                "请去掉 --dart-define=APP_ENV=dev 或改用 --flavor dev。"
        )
    }
}
