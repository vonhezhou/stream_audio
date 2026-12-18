plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "dev.streamaudio.stream_audio_example"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "dev.streamaudio.stream_audio_example"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        manifestPlaceholders["exampleActivity"] = ".MainActivity"
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    buildTypes {
        release {
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
        }
    }

    // 只有独立长播 APK 需要常亮与资源采样，普通 Release 不打包该入口。
    if (providers.gradleProperty("audioSoak").orNull == "true") {
        sourceSets.getByName("release").java.srcDir("src/soak/kotlin")
        buildTypes.getByName("release") {
            applicationIdSuffix = ".soak"
            manifestPlaceholders["exampleActivity"] = "dev.streamaudio.stream_audio_example.SoakActivity"
        }
    }

    // Keep the example's diagnostic harness available to AOT profile tests.
    // Release builds still exclude this source directory.
    sourceSets.getByName("profile").java.srcDir("src/debug/kotlin")
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
