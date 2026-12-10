plugins {
    id("com.android.application") version "9.3.1" apply false
    id("com.android.library") version "9.3.1" apply false
}

// kozoResolve: every resolvable configuration of every project, leniently: what a build downloads, with nothing
// built (.github/workflows/android-caches.yml fills the release's Gradle cache with it).
allprojects {
    tasks.register("kozoResolve") {
        doLast {
            configurations.filter { it.isCanBeResolved }.forEach { c ->
                c.incoming.artifactView { lenient(true) }.files.files
            }
        }
    }
}
