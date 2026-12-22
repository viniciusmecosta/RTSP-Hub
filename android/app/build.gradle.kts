import java.io.ByteArrayOutputStream

plugins {
    id("com.android.application")
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.rtsp.rtsp_hub"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "com.rtsp.rtsp_view"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    val releaseKeystore = providers.environmentVariable("RTSP_ANDROID_KEYSTORE").orNull
    if (!releaseKeystore.isNullOrBlank()) {
        signingConfigs.create("release") {
            storeFile = file(releaseKeystore)
            storePassword = providers.environmentVariable("RTSP_ANDROID_KEYSTORE_PASSWORD").get()
            keyAlias = providers.environmentVariable("RTSP_ANDROID_KEY_ALIAS").get()
            keyPassword = providers.environmentVariable("RTSP_ANDROID_KEY_PASSWORD").get()
        }
    }

    splits.abi.isUniversalApk = true
    packaging.jniLibs.excludes += "lib/x86/**"

    buildTypes {
        release {
            signingConfig = signingConfigs.findByName("release") ?: signingConfigs.getByName("debug")
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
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

abstract class BuildRustJniLibs : DefaultTask() {
    @get:Inject abstract val execOperations: ExecOperations
    @get:Internal abstract val workspace: DirectoryProperty
    @get:Internal abstract val ndk: DirectoryProperty
    @get:Input abstract val minSdk: Property<Int>
    @get:Input abstract val abis: ListProperty<String>
    @get:OutputDirectory abstract val jniLibs: DirectoryProperty

    @TaskAction
    fun build() {
        val version = ByteArrayOutputStream()
        val required = "4.1.2"
        val setup = "Instale o Cargo e execute cargo install cargo-ndk --version $required --locked"
        try {
            execOperations.exec {
                workingDir(workspace.get().asFile)
                commandLine("cargo", "ndk", "--version")
                standardOutput = version
            }
        } catch (error: GradleException) {
            throw GradleException(setup, error)
        }
        check(version.toString().trim() == "cargo-ndk $required") { setup }

        val outputDir = jniLibs.get().asFile
        outputDir.deleteRecursively()
        val pageSize = "-C link-arg=-Wl,-z,max-page-size=16384"
        execOperations.exec {
            workingDir(workspace.get().asFile)
            environment("ANDROID_NDK_HOME", ndk.get().asFile.absolutePath)
            environment("CARGO_TARGET_ARMV7_LINUX_ANDROIDEABI_RUSTFLAGS", pageSize)
            environment("CARGO_TARGET_AARCH64_LINUX_ANDROID_RUSTFLAGS", pageSize)
            environment("CARGO_TARGET_X86_64_LINUX_ANDROID_RUSTFLAGS", pageSize)
            commandLine("cargo", "ndk", "--platform", minSdk.get().toString(), "-o", outputDir)
            abis.get().forEach { args("-t", it) }
            args("build", "--release", "--locked", "-p", "rtsp-ffi")
        }
    }
}

if (providers.gradleProperty("rtspFfi").orElse("true").get().toBooleanStrict()) {
    val rust = rootProject.layout.projectDirectory.dir("../rust")
    val projectNdk = androidComponents.sdkComponents.ndkDirectory
    androidComponents.onVariants { variant ->
        val output = rootProject.layout.buildDirectory.dir("rustJniLibs/${variant.name}")
        val buildRust = tasks.register<BuildRustJniLibs>(variant.computeTaskName("build", "RustJniLibs")) {
            workspace.set(rust)
            inputs.files(rust.asFileTree.matching { exclude("target/**") })
                .withPathSensitivity(PathSensitivity.RELATIVE)
            ndk.set(projectNdk)
            inputs.file(projectNdk.map { it.file("source.properties") })
            minSdk.set(variant.minSdk.apiLevel)
            abis.set(listOf("armeabi-v7a", "arm64-v8a", "x86_64"))
            jniLibs.set(output)
        }
        variant.sources.jniLibs!!.addGeneratedSourceDirectory(buildRust, BuildRustJniLibs::jniLibs)
    }
}
