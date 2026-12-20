group = "io.sequentia.ambra.store"
version = "1.0"

plugins {
    id("com.android.library")
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

android {
    namespace = "io.sequentia.ambra.store"
    compileSdk = flutter.compileSdkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        minSdk = 24
    }

    dependencies {
        // The same Tink the storage plugin 9.2.4 uses, to read its encrypted entries without making a key.
        implementation("com.google.crypto.tink:tink-android:1.9.0")
        testImplementation("junit:junit:4.13.2")
    }

    testOptions {
        unitTests {
            all {
                it.testLogging {
                    events("passed", "skipped", "failed")
                }
            }
        }
    }
}
