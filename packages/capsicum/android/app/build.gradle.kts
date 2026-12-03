import java.util.Properties
import java.io.FileInputStream

plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// google-services.json は .gitignore で除外されている（メンテナの手元にしか無い）。
// ⚠ 無条件に適用すると :app:processDebugGoogleServices でビルドが落ちるので、
// ファイルがあるときだけ当てる（#1180）。
//
// ⚠⚠ 実行時はこれで困らない。`_initFirebase()` が例外を握って rethrow しないので、
// プラグインが無い＝プッシュ通知だけ使えない、に揃う（RELAY_SECRET / SENTRY_DSN が
// 無いときと同じ扱い・docs/dev-environment.md「置かないと何が使えないか」）。
//
// ⚠ `plugins {}` の中では条件分岐できないので `apply(plugin = ...)` 形式。
// 版は android/settings.gradle.kts の `apply false` で解決済み。
if (project.file("google-services.json").exists()) {
    apply(plugin = "com.google.gms.google-services")
} else {
    logger.lifecycle(
        "capsicum: google-services.json がないため Firebase を組み込みません" +
            "（プッシュ通知だけ使えません）",
    )
}

val keystorePropertiesFile = rootProject.file("key.properties")
val keystoreProperties = Properties()
if (keystorePropertiesFile.exists()) {
    keystoreProperties.load(FileInputStream(keystorePropertiesFile))
}

android {
    namespace = "net.shrieker.capsicum"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        isCoreLibraryDesugaringEnabled = true
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "net.shrieker.capsicum"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (keystorePropertiesFile.exists()) {
            create("release") {
                keyAlias = keystoreProperties["keyAlias"] as String
                keyPassword = keystoreProperties["keyPassword"] as String
                storeFile = file(keystoreProperties["storeFile"] as String)
                storePassword = keystoreProperties["storePassword"] as String
            }
        }
    }

    buildTypes {
        debug {
            applicationIdSuffix = ".debug"
        }
        release {
            signingConfig = if (keystorePropertiesFile.exists()) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
        }
    }
}

// Kotlin 2.4 で android { kotlinOptions {} } はエラーになった（#1280）。
kotlin {
    compilerOptions {
        jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17)
    }
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
    // Play にこのアプリの更新があるかを見る (#1416・In-App Updates)。
    // ⚠ 更新の流れ（flexible / immediate）は使わず、有無を見てストアを開くだけ。
    implementation("com.google.android.play:app-update:2.1.0")
}

flutter {
    source = "../.."
}
