import java.util.Properties

plugins {
    id("com.android.application")
    id("com.google.gms.google-services")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// The release key, from android/key.properties or, in CI, the environment
// (see the README's "Release builds"). Neither is in git.
val keyProperties = Properties().apply {
    val file = rootProject.file("key.properties")
    if (file.exists()) file.inputStream().use { load(it) }
}

// Each value's name in key.properties, then in the environment. A blank
// value counts as unset, so it falls through to the environment.
val releaseKeyNames = listOf(
    "storeFile" to "ANDROID_KEYSTORE_PATH",
    "storePassword" to "ANDROID_KEYSTORE_PASSWORD",
    "keyAlias" to "ANDROID_KEY_ALIAS",
    "keyPassword" to "ANDROID_KEY_PASSWORD",
)
val releaseKey: Map<String, String?> = releaseKeyNames.associate { (property, env) ->
    property to (
        keyProperties.getProperty(property)?.takeIf { it.isNotBlank() }
            ?: System.getenv(env)?.takeIf { it.isNotBlank() }
    )
}
val missingReleaseKey = releaseKeyNames
    .filter { (property, _) -> releaseKey[property] == null }
    .joinToString { (property, env) -> "$property ($env)" }

android {
    namespace = "com.pulsesync.pulsesync_mobile"
    // androidx.core 1.19 (from flutter_local_notifications) needs 37 to
    // compile against; targetSdk, which sets runtime behaviour, stays put.
    compileSdk = 37
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
        // flutter_local_notifications needs it, scheduled notifications or not.
        isCoreLibraryDesugaringEnabled = true
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.pulsesync.pulsesync_mobile"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (missingReleaseKey.isEmpty()) {
            create("release") {
                storeFile = file(releaseKey.getValue("storeFile")!!)
                storePassword = releaseKey.getValue("storePassword")
                keyAlias = releaseKey.getValue("keyAlias")
                keyPassword = releaseKey.getValue("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            // Never the debug key: anyone can sign with that.
            signingConfig = signingConfigs.findByName("release")
        }
    }
}

// At build time, not configuration, so debug builds need no key.
tasks.named { it == "preReleaseBuild" }.configureEach {
    // A local, not the script's property: the configuration cache can't
    // store references to the build script.
    val missing = missingReleaseKey
    doFirst {
        if (missing.isNotEmpty()) {
            throw GradleException(
                "No release key: $missing not set. Set " +
                    (if (", " in missing) "them" else "it") + " in " +
                    "android/key.properties or the environment (see the " +
                    "README's \"Release builds\").",
            )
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
