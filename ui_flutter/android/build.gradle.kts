import com.android.build.api.variant.LibraryAndroidComponentsExtension

allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

// HSPTerm Android: app/build.gradle.kts pins NDK 25.2.9519653. Flutter leaves plugin modules on
// AGP's default NDK (28.2), which AGP would download for their native builds (jni, cargokit), so
// keep the whole build on the pinned NDK. The super_native_extensions 0.9.1 fork still compiles
// against android-31, below the minimum its AndroidX dependencies declare; the fork is
// checksummed by tools/prepare_native_extensions.py and must stay untouched, so raise it here.
// finalizeDsl runs after each plugin's own build script, which would otherwise win.
val hsptermNdkVersion = "25.2.9519653"
val hsptermPluginCompileSdk = 36 // flutter.compileSdkVersion of the app module
subprojects {
    plugins.withId("com.android.library") {
        extensions.findByType(LibraryAndroidComponentsExtension::class.java)?.finalizeDsl { ext ->
            ext.ndkVersion = hsptermNdkVersion
            ext.compileSdk = hsptermPluginCompileSdk
        }
    }
}

// Gradle 9 removed Project.exec(); the cargokit copies bundled with super_native_extensions and
// irondash_engine_context still call it from their cargo build tasks.
apply(from = "cargokit_gradle9_exec.gradle")

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}
subprojects {
    project.evaluationDependsOn(":app")
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
