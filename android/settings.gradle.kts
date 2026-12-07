// Kozo's Android app: Invar's native host (its Java from the pinned invar checkout, scripts/fetch-pion.sh) and Kozo's
// bridge, around the program built by pionc (scripts/build-android-apk.sh puts libinvar_android.so in place).
pluginManagement {
    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}
dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        google()
        mavenCentral()
    }
}
rootProject.name = "kozo-android"
include(":invar", ":app")
