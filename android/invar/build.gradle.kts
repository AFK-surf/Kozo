// Invar's Android host (dev.invar: MainActivity, MBView, the text and image engines, native views), compiled from the
// invar checkout pinned in scripts/pion-env.sh, as its own library: its resources make dev.invar.R.
plugins {
    id("com.android.library")
}

val invarDir: String = providers.gradleProperty("kozo.invarDir").orNull
    ?: System.getenv("KOZO_INVAR_DIR")
    ?: error("set KOZO_INVAR_DIR (scripts/fetch-pion.sh) or -Pkozo.invarDir")

android {
    namespace = "dev.invar"
    compileSdk = 36
    defaultConfig {
        minSdk = 26
        consumerProguardFiles("consumer-rules.pro")
    }
    sourceSets {
        getByName("main") {
            java.directories.add("$invarDir/android/app/src/main/java")
            java.directories.add("$invarDir/android/jzlib/src")
            res.directories.add("$invarDir/android/app/src/main/res")
        }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    lint {
        abortOnError = false
        checkReleaseBuilds = false
    }
}

dependencies {
    // What Invar's host compiles against (its scripts/fetch-android-compile-jars.py), here with their own dependencies.
    implementation("androidx.core:core:1.16.0")
    implementation("androidx.window:window:1.5.1")
    implementation("androidx.window:window-java:1.5.1")
    implementation("androidx.window:window-core:1.5.1")
    implementation("androidx.webkit:webkit:1.14.0")
    implementation("androidx.annotation:annotation-experimental:1.4.1")
    implementation("androidx.media3:media3-common:1.8.0")
    implementation("androidx.media3:media3-datasource:1.8.0")
    implementation("androidx.media3:media3-exoplayer:1.8.0")
    implementation("androidx.media3:media3-extractor:1.8.0")
}
