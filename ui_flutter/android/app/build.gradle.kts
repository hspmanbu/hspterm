import org.gradle.api.GradleException
import org.gradle.api.file.ConfigurableFileCollection
import org.gradle.api.file.DirectoryProperty
import org.gradle.api.file.FileSystemOperations
import org.gradle.api.file.RegularFileProperty
import org.gradle.api.provider.ListProperty
import org.gradle.api.provider.MapProperty
import org.gradle.api.provider.Property
import org.gradle.api.tasks.Input
import org.gradle.api.tasks.InputFile
import org.gradle.api.tasks.InputFiles
import org.gradle.api.tasks.Internal
import org.gradle.api.tasks.OutputFile
import org.gradle.api.tasks.PathSensitivity
import org.gradle.api.tasks.TaskAction
import org.gradle.process.ExecOperations
import java.io.File

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// HSPTerm Android: the Rust core (crates/frb-bridge) is built by cargo with the
// pinned NDK toolchain and packaged from src/main/jniLibs. The toolchain is
// injected through environment variables only, so .cargo/config.toml and the
// Linux/Windows CMake builds stay untouched.
val hsptermNdkVersion = "25.2.9519653"
val hsptermRustTarget = "aarch64-linux-android"
val hsptermAbi = "arm64-v8a"
val hsptermRustLib = "libhspterm_frb_bridge.so"
val hsptermMinSdk = maxOf(flutter.minSdkVersion, 23)
val hsptermRoot = rootProject.layout.projectDirectory.dir("../..").asFile
val hsptermAndroidSdk = androidComponents.sdkComponents.sdkDirectory.get().asFile
val hsptermNdkHostTag = when {
    System.getProperty("os.name").startsWith("Mac") -> "darwin-x86_64"
    System.getProperty("os.name").startsWith("Windows") -> "windows-x86_64"
    else -> "linux-x86_64"
}
val hsptermToolchainBin =
    File(hsptermAndroidSdk, "ndk/$hsptermNdkVersion/toolchains/llvm/prebuilt/$hsptermNdkHostTag/bin")
// NDK clang wrappers exist for discrete API levels; use the newest one <= minSdk.
val hsptermClangApi = hsptermToolchainBin.list { _, name -> name.matches(Regex("$hsptermRustTarget\\d+-clang")) }
    .orEmpty()
    .mapNotNull { Regex("(\\d+)-clang$").find(it)?.groupValues?.get(1)?.toInt() }
    .filter { it <= hsptermMinSdk }
    .maxOrNull() ?: 21
val hsptermCargoTargetDir =
    System.getenv("CARGO_TARGET_DIR")?.takeIf { it.isNotBlank() }?.let(::File) ?: File(hsptermRoot, "target")
val hsptermRustSources: ConfigurableFileCollection = files(fileTree(hsptermRoot) {
    include("Cargo.toml", "Cargo.lock", "rust-toolchain.toml", ".cargo/config.toml")
    include("crates/**", "vendor/**")
    exclude("**/target/**", "**/tests/ref/**")
})

fun locateCargo(): File {
    System.getenv("CARGO")?.takeIf { it.isNotBlank() }?.let { return File(it) }
    val rustupCargo = File(System.getProperty("user.home"), ".cargo/bin/cargo")
    if (rustupCargo.isFile) return rustupCargo
    return System.getenv("PATH").orEmpty().split(File.pathSeparator).asSequence()
        .map { File(it, "cargo") }
        .firstOrNull { it.canExecute() }
        ?: throw GradleException("cargo not found: install Rustup (https://rustup.rs) or set CARGO")
}

/** Runs cargo for one Android target, then copies and strips the cdylib into jniLibs. */
abstract class HsptermCargoBuildTask : DefaultTask() {
    @get:InputFile
    abstract val cargoExecutable: RegularFileProperty

    @get:Input
    abstract val cargoArguments: ListProperty<String>

    @get:Input
    abstract val toolchainEnv: MapProperty<String, String>

    @get:Input
    abstract val rustTarget: Property<String>

    @get:Input
    abstract val rustLibName: Property<String>

    @get:Internal
    abstract val targetDir: RegularFileProperty

    @get:Internal
    abstract val rustProjectDir: DirectoryProperty

    @get:InputFiles
    @get:PathSensitive(PathSensitivity.RELATIVE)
    abstract val rustSources: ConfigurableFileCollection

    @get:InputFile
    abstract val stripTool: RegularFileProperty

    @get:OutputFile
    abstract val jniLibrary: RegularFileProperty

    @get:Inject
    abstract val execOperations: ExecOperations

    @get:Inject
    abstract val fileOperations: FileSystemOperations

    @TaskAction
    fun build() {
        val built = File(targetDir.get().asFile, "${rustTarget.get()}/release/${rustLibName.get()}")
        execOperations.exec {
            workingDir = rustProjectDir.get().asFile
            executable = cargoExecutable.get().asFile.absolutePath
            args(cargoArguments.get())
            environment(toolchainEnv.get())
            standardOutput = System.out
            errorOutput = System.err
        }
        if (!built.isFile) {
            throw GradleException("cargo finished but $built is missing")
        }
        val output = jniLibrary.get().asFile
        fileOperations.copy {
            from(built)
            into(output.parentFile)
        }
        execOperations.exec {
            commandLine(stripTool.get().asFile.absolutePath, "--strip-unneeded", output.absolutePath)
        }
        logger.lifecycle("HSPTerm: packaged ${output.path} (${output.length() / 1024 / 1024} MB)")
    }
}

val hsptermClang = File(hsptermToolchainBin, "$hsptermRustTarget$hsptermClangApi-clang")
if (!hsptermClang.canExecute() || !File(hsptermToolchainBin, "llvm-ar").canExecute()) {
    throw GradleException(
        "NDK $hsptermNdkVersion toolchain not found at ${hsptermToolchainBin.path}; " +
            "install it with: sdkmanager --install \"ndk;$hsptermNdkVersion\""
    )
}
val hsptermCargoBuild = tasks.register<HsptermCargoBuildTask>("cargoBuildAndroid") {
    group = "build"
    description =
        "Builds $hsptermRustLib (hspterm-frb-bridge) for $hsptermRustTarget with NDK $hsptermNdkVersion."
    cargoExecutable.set(locateCargo())
    cargoArguments.set(
        listOf("build", "-p", "hspterm-frb-bridge", "--release", "--locked", "--target", hsptermRustTarget)
    )
    val envTarget = hsptermRustTarget.uppercase().replace('-', '_')
    toolchainEnv.set(
        mapOf(
            "CARGO_TARGET_${envTarget}_LINKER" to hsptermClang.path,
            "CC_${hsptermRustTarget}" to hsptermClang.path,
            "CXX_${hsptermRustTarget}" to "${hsptermClang.path}++",
            "AR_${hsptermRustTarget}" to File(hsptermToolchainBin, "llvm-ar").path,
            // flutter build apk launches Gradle with a minimal environment (no HOME);
            // rustup resolves ~/.rustup and ~/.cargo through it.
            "HOME" to System.getProperty("user.home"),
        )
    )
    rustTarget.set(hsptermRustTarget)
    rustLibName.set(hsptermRustLib)
    targetDir.set(hsptermCargoTargetDir)
    rustProjectDir.set(hsptermRoot)
    rustSources.from(hsptermRustSources)
    stripTool.set(File(hsptermToolchainBin, "llvm-strip"))
    jniLibrary.set(layout.projectDirectory.file("src/main/jniLibs/$hsptermAbi/$hsptermRustLib"))
}

tasks.named("preBuild") { dependsOn(hsptermCargoBuild) }

android {
    namespace = "dev.hspterm.hspterm"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = hsptermNdkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "dev.hspterm.hspterm"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        // super_native_extensions (super_clipboard / super_drag_and_drop) requires minSdk 23.
        minSdk = hsptermMinSdk
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        ndk {
            // Android ships arm64-v8a only; cargoBuildAndroid builds the same single target.
            abiFilters += hsptermAbi
        }
    }

    packaging {
        jniLibs {
            // abiFilters does not cover native libraries shipped inside plugin AARs (the jni
            // plugin builds libdartjni.so for every ABI), so drop the other ABIs here.
            excludes += setOf("**/armeabi-v7a/**", "**/x86/**", "**/x86_64/**")
        }
    }

    buildTypes {
        release {
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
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
