import java.io.FileInputStream
import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("key.properties")
if (keystorePropertiesFile.exists()) {
    FileInputStream(keystorePropertiesFile).use { keystoreProperties.load(it) }
}

fun resolveSigningValue(propKey: String, envKey: String): String? {
    val prop = keystoreProperties.getProperty(propKey)?.trim()
    if (!prop.isNullOrEmpty()) return prop
    val env = System.getenv(envKey)?.trim()
    return if (!env.isNullOrEmpty()) env else null
}

val releaseStoreFilePath = resolveSigningValue("storeFile", "FEDMIND_KEYSTORE_PATH")
val releaseStorePassword = resolveSigningValue("storePassword", "FEDMIND_KEYSTORE_PASSWORD")
val releaseKeyAlias = resolveSigningValue("keyAlias", "FEDMIND_KEY_ALIAS")
val releaseKeyPassword = resolveSigningValue("keyPassword", "FEDMIND_KEY_PASSWORD")
val releaseStoreFile = releaseStoreFilePath?.let { path ->
    val direct = file(path)
    if (direct.exists()) direct else rootProject.file(path)
}
val hasReleaseSigning = releaseStoreFile?.exists() == true &&
    !releaseStorePassword.isNullOrEmpty() &&
    !releaseKeyAlias.isNullOrEmpty() &&
    !releaseKeyPassword.isNullOrEmpty()

if (hasReleaseSigning) {
    logger.lifecycle("[FedMind] Android release signing configured using keystore: ${releaseStoreFile!!.name}")
} else {
    logger.lifecycle("[FedMind] Warning: Release keystore not configured; falling back to debug signing.")
}

val requireReleaseSigning =
    System.getenv("FEDMIND_REQUIRE_RELEASE_SIGNING")?.equals("true", ignoreCase = true) == true ||
    System.getenv("CI")?.equals("true", ignoreCase = true) == true ||
    project.findProperty("requireReleaseSigning")?.toString()?.equals("true", ignoreCase = true) == true

val isReleaseBuildRequested = gradle.startParameter.taskNames.any {
    it.contains("Release", ignoreCase = true)
}
if (requireReleaseSigning && isReleaseBuildRequested && !hasReleaseSigning) {
    throw GradleException(
        "Release keystore is required for production/CI builds. " +
            "Configure android/key.properties or FEDMIND_KEYSTORE_* environment variables."
    )
}

android {
    namespace = "com.fedmind.fedmind_mobile_app"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = "28.2.13676358"

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "com.fedmind.fedmind_mobile_app"
        minSdk = 33
        targetSdk = flutter.targetSdkVersion
        ndk {
            abiFilters.addAll(listOf("arm64-v8a"))
        }
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (hasReleaseSigning) {
            create("release") {
                storeFile = releaseStoreFile
                storePassword = releaseStorePassword
                keyAlias = releaseKeyAlias
                keyPassword = releaseKeyPassword
            }
        }
    }

    buildTypes {
        release {
            // Use production keystore via android/key.properties or FEDMIND_KEYSTORE_* env vars when present.
            signingConfig = if (hasReleaseSigning) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
        }
    }

    androidResources {
        noCompress += listOf("task")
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
    implementation("com.google.mediapipe:tasks-vision:0.10.29")
    implementation("com.google.mlkit:face-detection:16.1.7")
}
