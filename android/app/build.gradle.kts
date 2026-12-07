// Kozo for Android: surf.afk.kozo. The native program (libinvar_android.so, arm64-v8a + x86_64) and the fonts are
// made by scripts/build-android-apk.sh, which hands their folders here (kozo.jniLibs, kozo.assets) and signs the APK.
plugins {
    id("com.android.application")
}

// The release this APK is, as the server's (`KOZO_VERSION`, vYYYY.M.N): versionName without its v, versionCode
// growing with it (YYYY·10000 + M·100 + N: 2026.12.2 is 20261202).
val kozoVersion: String = (System.getenv("KOZO_VERSION") ?: "").ifEmpty { "v2026.12.2" }
val versionParts = Regex("""^v?(\d{4})\.(\d{1,2})\.(\d{1,2})(?:-[0-9A-Za-z.-]+)?$""").find(kozoVersion)?.groupValues
    ?: throw GradleException("KOZO_VERSION must be vYYYY.M.N, not $kozoVersion")
val kozoVersionCode = versionParts[1].toInt() * 10000 + versionParts[2].toInt() * 100 + versionParts[3].toInt()

val jniLibsDir: String? = providers.gradleProperty("kozo.jniLibs").orNull
val assetsDir: String? = providers.gradleProperty("kozo.assets").orNull

android {
    namespace = "surf.afk.kozo"
    compileSdk = 36
    defaultConfig {
        applicationId = "surf.afk.kozo"
        minSdk = 26
        targetSdk = 35
        versionCode = kozoVersionCode
        versionName = kozoVersion.removePrefix("v")
        ndk {
            abiFilters += listOf("arm64-v8a", "x86_64")
        }
    }
    sourceSets {
        getByName("main") {
            if (jniLibsDir != null) jniLibs.directories.add(jniLibsDir)
            if (assetsDir != null) assets.directories.add(assetsDir)
        }
    }
    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
            // signed by scripts/build-android-apk.sh (apksigner, v2 + v3)
            signingConfig = null
        }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    packaging {
        // the .so stored uncompressed and page-aligned: mapped straight from the APK
        jniLibs.useLegacyPackaging = false
    }
    androidResources {
        // fonts are read by path once copied out (Bridge.fonts): stored, not deflated twice
        noCompress += listOf("ttf")
    }
    lint {
        abortOnError = false
        checkReleaseBuilds = false
    }
    dependenciesInfo {
        includeInApk = false
        includeInBundle = false
    }
}

dependencies {
    implementation(project(":invar"))
}
