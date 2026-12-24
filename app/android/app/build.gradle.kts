import java.io.File
import java.io.FileInputStream
import java.util.Properties
import org.gradle.api.GradleException

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Release signing. The keystore + passwords come from key.properties (gitignored;
// the keystore itself lives OUT of the repo at ~/.config/sequentia/). Without it a
// checkout still configures — the release build falls back to debug signing so a
// local `flutter run --release` works, but a DISTRIBUTED build must have it.
val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("key.properties")
if (keystorePropertiesFile.exists()) {
    keystoreProperties.load(FileInputStream(keystorePropertiesFile))
}

android {
    namespace = "io.sequentia.ambra"
    compileSdk = flutter.compileSdkVersion
    // Pin to the NDK we have fully installed (and that built the jniLibs .so),
    // instead of flutter.ndkVersion, whose default NDK auto-download was
    // landing incomplete (missing source.properties -> [CXX1101]).
    ndkVersion = "29.0.14206865"

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "io.sequentia.ambra"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        // The secret store's device proofs (src/androidTest): they run in the app's own process, on what
        // the released app left on the phone. A test source set: no release build contains them.
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
    }

    signingConfigs {
        create("release") {
            if (keystorePropertiesFile.exists()) {
                keyAlias = keystoreProperties["keyAlias"] as String
                keyPassword = keystoreProperties["keyPassword"] as String
                storeFile = (keystoreProperties["storeFile"] as String).let { file(it) }
                storePassword = keystoreProperties["storePassword"] as String
                // v1 (JAR) + v2 both enabled so the APK installs across every supported
                // API level (minSdk 24); v3 stays default-on for future key rotation.
                enableV1Signing = true
                enableV2Signing = true
            }
        }
    }

    buildTypes {
        release {
            // Release-signed with the stable Ambra key when key.properties is present
            // (a distributable, UPDATABLE APK — a debug key is machine-specific and gets
            // rejected as an invalid/mismatched package on install). Falls back to debug
            // only for a local checkout without the secret.
            signingConfig = if (keystorePropertiesFile.exists())
                signingConfigs.getByName("release")
            else
                signingConfigs.getByName("debug")
            // Keep what WorkManager reaches by reflection (see proguard-rules.pro).
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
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
    // The leaf wallet's scheduled pass while the app is closed (LeafSyncWorker).
    implementation("androidx.work:work-runtime-ktx:2.10.0")
    implementation("androidx.core:core-ktx:1.13.1")
    androidTestImplementation("androidx.test:runner:1.3.0")
    androidTestImplementation("junit:junit:4.12")
    androidTestImplementation("com.google.crypto.tink:tink-android:1.9.0")
}

// Release native libraries (libapp.so, libambra_core.so, etc.) must not embed
// builder home-directory paths (/home/, /Users/, Windows drive:\Users\, or $HOME/).
// Flutter embeds .dart_tool/flutter_build/dart_plugin_registrant.dart by its
// absolute file:// URI in libapp.so, so distributable release builds run through
// scripts/build-release-apk.sh from a fixed directory outside /home/ and /Users/
// and cross-compile ambra_core via scripts/build-core-android.sh with
// --remap-path-prefix. Pass -PallowHomePaths=true (or AMBRA_ALLOW_HOME_PATHS=1)
// only for local-only release testing from a home-directory checkout.
val allowHomePathsProvider =
    providers.gradleProperty("allowHomePaths")
        .map { it.toBoolean() }
        .orElse(providers.environmentVariable("AMBRA_ALLOW_HOME_PATHS").map { it == "1" })
        .orElse(false)
val releaseBuilderHomeProvider = providers.environmentVariable("HOME").orElse("")

tasks.matching { it.name.matches(Regex("^strip.*ReleaseDebugSymbols$")) }.configureEach {
    inputs.property("allowHomePathsInRelease", allowHomePathsProvider)
    inputs.property("releaseBuilderHome", releaseBuilderHomeProvider)
    doLast {
        if (allowHomePathsProvider.get()) {
            return@doLast
        }
        val soFiles = outputs.files.asFileTree.matching { include("**/*.so") }.files.sorted()
        if (soFiles.none { it.name == "libapp.so" }) {
            throw GradleException(
                "Release native path check failed: libapp.so not found in ${name} outputs."
            )
        }
        // Case-sensitive for /home/ and /Users/ so lowercase API routes like /v1/users/ do not match.
        val asciiPatterns = mutableListOf(
            Regex("/home/[A-Za-z0-9._-]+/"),
            Regex("/Users/[A-Za-z0-9._-]+/"),
            Regex("[A-Za-z]:[/\\\\]Users[/\\\\][A-Za-z0-9._ -]+[/\\\\]"),
        )
        val utf16Prefixes = linkedSetOf("/home/", "/Users/", ":\\Users\\", ":/Users/")
        val rawHome = releaseBuilderHomeProvider.get()
        val builderHomes = linkedSetOf<String>()
        if (rawHome.isNotEmpty()) {
            builderHomes.add(rawHome.trimEnd('/'))
            try {
                builderHomes.add(File(rawHome).canonicalPath.trimEnd('/'))
            } catch (_: Exception) {
                // Keep logical HOME if canonical resolution fails.
            }
        }
        for (homeDir in builderHomes) {
            if (homeDir.isNotEmpty() && homeDir != "/" && homeDir != "/tmp" && homeDir != "/var/tmp") {
                val prefix = "$homeDir/"
                asciiPatterns.add(Regex(Regex.escape(prefix)))
                utf16Prefixes.add(prefix)
            }
        }
        val utf16Needles = utf16Prefixes.map { it.toByteArray(Charsets.UTF_16LE) }
        val failures = mutableListOf<String>()
        for (so in soFiles) {
            val bytes = so.readBytes()
            val text = String(bytes, Charsets.ISO_8859_1)
            val hits = linkedSetOf<String>()
            for (pattern in asciiPatterns) {
                for (match in pattern.findAll(text)) {
                    var lo = match.range.first
                    while (lo > 0 && lo > match.range.first - 200 && (bytes[lo - 1].toInt() and 0xFF) in 32..126) {
                        lo--
                    }
                    var hi = match.range.last + 1
                    val limit = minOf(bytes.size, hi + 200)
                    while (hi < limit && (bytes[hi].toInt() and 0xFF) in 32..126) {
                        hi++
                    }
                    hits.add(String(bytes, lo, hi - lo, Charsets.ISO_8859_1))
                    if (hits.size >= 10) break
                }
                if (hits.size >= 10) break
            }
            if (hits.size < 10) {
                for (needle in utf16Needles) {
                    if (needle.isEmpty() || bytes.size < needle.size) continue
                    val first = needle[0]
                    var idx = 0
                    val maxIdx = bytes.size - needle.size
                    while (idx <= maxIdx) {
                        if (bytes[idx] == first) {
                            var match = true
                            for (j in 1 until needle.size) {
                                if (bytes[idx + j] != needle[j]) {
                                    match = false
                                    break
                                }
                            }
                            if (match) {
                                hits.add("(utf-16le) ${String(needle, Charsets.UTF_16LE)}")
                                break
                            }
                        }
                        idx++
                    }
                }
            }
            if (hits.isNotEmpty()) {
                val rel = so.parentFile?.name?.let { "$it/${so.name}" } ?: so.name
                failures.add("$rel:\n" + hits.joinToString("\n") { "    $it" })
            }
        }
        if (failures.isNotEmpty()) {
            throw GradleException(
                "Release native libraries embed builder home-directory path(s):\n" +
                    failures.joinToString("\n") +
                    "\nBuild release APKs with scripts/build-release-apk.sh (fixed directory outside /home/ and /Users/, " +
                    "with Rust --remap-path-prefix). Pass -PallowHomePaths=true only for local-only testing."
            )
        }
    }
}
