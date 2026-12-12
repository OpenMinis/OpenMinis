import java.security.MessageDigest
import java.time.LocalDateTime
import java.util.Properties
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
    id("org.jetbrains.kotlin.plugin.serialization")
    id("com.google.devtools.ksp")
}

// Build-time customization values that must NOT ship in the public
// open-source mirror. `provider-customization.properties` is tracked in the PRIVATE
// MinisApp repo (with real values) and listed under `private:` in
// PUBLISH_MANIFEST.yml so it is never synced; the public repo ships only
// `provider-customization.properties.example` (empty values). A build without a
// configured value compiles fine but fails at runtime the first time the
// value is required (see ClaudeOAuthManager). See docs/PUBLISH_POLICY.md.
val appCustomization = Properties().apply {
    val f = rootProject.file("app/provider-customization.properties")
    if (f.exists()) f.inputStream().use { load(it) }
}
fun customizationValue(key: String): String =
    (appCustomization.getProperty(key) ?: "").replace("\"", "\\\"")

// [FEAT-261115-06] Usage statistics are configured at build time only: the
// endpoint and this version's signing key come from the Gradle property or the
// environment variable of the same name, and both default to "". With either
// one empty the statistics client does nothing at all (see
// com.openminis.app.stats.StatsSettings). Neither value is ever in the source.
fun statsBuildValue(name: String): String =
    ((findProperty(name) as String?) ?: System.getenv(name) ?: "")
        .trim().replace("\\", "\\\\").replace("\"", "\\\"")

android {
    namespace = "com.openminis.app"
    // [T-android-dynamic-island] Bumped 35→36 so the Android 16 (Baklava)
    // Live Updates APIs — Notification.ProgressStyle, FLAG_PROMOTED_ONGOING,
    // NotificationManager.canPostPromotedNotifications(), setShortCriticalText —
    // are available to compile against. targetSdk stays 35 to avoid pulling in
    // Android 16 behavior changes; the Live Updates path is runtime-gated on
    // Build.VERSION.SDK_INT >= 36 (see DynamicIslandSupport / AgentForegroundService).
    compileSdk = 36

    defaultConfig {
        applicationId = "com.openminis.app"
        minSdk = 26
        targetSdk = 35
        versionCode = 48
        versionName = "1.16-beta.10"

        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"

        // DEV_TOOLS gates the on-device developer tooling (127.0.0.1:5321
        // debug server, LLM request log, StreamJitterProbe markers). It is
        // true for `debug` and, by default, the `perf` build type below;
        // `perf` can opt out with -Pminis.perfDevTools=false. False for
        // `release`. Kept separate from BuildConfig.DEBUG so a non-debuggable
        // build can still carry the tooling.
        buildConfigField("boolean", "DEV_TOOLS", "false")

        // System prompt prefix required by Anthropic for Claude Code OAuth
        // credentials. Empty in the public mirror (see provider-customization.properties).
        buildConfigField(
            "String",
            "ANTHROPIC_OAUTH_IDENTIFIER_PROMPT",
            "\"${customizationValue("ANTHROPIC_OAUTH_IDENTIFIER_PROMPT")}\""
        )

        // [T15-channels] In-app update. Every build and every update channel
        // checks GitHub Releases of this one repository: stable reads only
        // prerelease=false, beta also reads the prereleases, which are tagged
        // `0-beta-build<N>` so that 1.12-1.15 clients (which ignore the
        // prerelease flag and cut a tag at its first '-') see them as version
        // 0 and never offer them. UPDATE_CHANNEL is the channel a fresh
        // install starts on; the user can switch to beta in About.
        buildConfigField("String", "RELEASE_REPO", "\"OpenMinis/OpenMinis\"")
        buildConfigField("String", "UPDATE_CHANNEL", "\"stable\"")

        // [FEAT-261115-06] Usage statistics; empty unless the build injects them.
        buildConfigField("String", "STATS_ENDPOINT", "\"${statsBuildValue("MINIS_STATS_ENDPOINT")}\"")
        buildConfigField("String", "STATS_VERSION_KEY", "\"${statsBuildValue("MINIS_STATS_VERSION_KEY")}\"")
        // [FEAT-261115-11] The privacy policy page "Learn more" links to (https
        // only); empty shows a "link to come" line instead.
        // [FEAT-261115-12] Dev builds only: a shorter round interval in seconds
        // for verification (min 60). Ignored unless the channel is dev, and
        // forced empty for release builds below.
        buildConfigField("String", "STATS_NEXT_AFTER", "\"${statsBuildValue("MINIS_STATS_NEXT_AFTER")}\"")
        buildConfigField("String", "STATS_PRIVACY_URL", "\"${statsBuildValue("MINIS_STATS_PRIVACY_URL")}\"")
        // The channel the statistics report: dev for debug / perf, release or
        // beta (a -beta versionName) for release builds; set per build type below.
        buildConfigField("String", "STATS_CHANNEL", "\"dev\"")

        ndk {
            abiFilters += listOf("arm64-v8a")
        }

        externalNativeBuild {
            cmake {
                cppFlags += "-std=c++17"
                arguments += "-DANDROID_STL=c++_shared"
            }
        }
    }

    externalNativeBuild {
        cmake {
            path = file("src/main/cpp/CMakeLists.txt")
            version = "3.22.1"
        }
    }

    // [CHORE-261114-01] Release signing from a keystore outside the repo.
    // It holds the SAME key and certificate as the debug keystore that signed
    // every published build; only the alias and the password differ. Never
    // change the certificate subject (or generate a new key): Android refuses
    // to install an update signed by a different certificate, so every
    // existing user would have to uninstall first and lose their data.
    // Used only when both the path and the password are in the environment;
    // otherwise `release` and `perf` keep the debug config, so a machine
    // without the keystore builds as before. A missing variable never fails
    // the configuration phase.
    val minisKeystorePath = System.getenv("MINIS_KEYSTORE_PATH").orEmpty()
    val minisKeystorePassword = System.getenv("MINIS_KEYSTORE_PASSWORD").orEmpty()
    val minisSigning = minisKeystorePath.isNotEmpty() && minisKeystorePassword.isNotEmpty()
    signingConfigs {
        if (minisSigning) {
            create("minis") {
                storeFile = file(minisKeystorePath)
                storePassword = minisKeystorePassword
                keyAlias = System.getenv("MINIS_KEY_ALIAS")?.takeIf { it.isNotEmpty() } ?: "minis"
                keyPassword = minisKeystorePassword
            }
        }
    }
    val releaseSigning = signingConfigs.getByName(if (minisSigning) "minis" else "debug")
    // `debug` signs with the same keystore when it is available, so a debug
    // build made on the maintainer's machine no longer depends on the
    // per-machine ~/.android/debug.keystore. Stricter than release on
    // purpose: the file must also exist, so a stale path falls back to the
    // Android default debug signing instead of failing a debug build.
    // Without the variables nothing is assigned and `debug` is exactly the
    // Android default, which is what an outside contributor gets.
    val minisDebugSigning = minisSigning && file(minisKeystorePath).isFile

    buildTypes {
        getByName("debug") {
            buildConfigField("boolean", "DEV_TOOLS", "true")
            if (minisDebugSigning) {
                signingConfig = signingConfigs.getByName("minis")
            }
        }
        // `perf`: the debug variant minus android:debuggable. ART refuses to
        // AOT-compile a debuggable app (`cmd package compile -m speed`
        // silently downgrades to `verify`) and runs it interpreter + JIT in
        // debuggable mode; simpleperf on a streaming turn showed the main
        // thread ~94% inside the interpreter. Frame-cost measurements taken
        // on `debug` therefore do not represent what users run. `perf` keeps
        // the debug server and probes (DEV_TOOLS) so the measurement harness
        // works, but is profileable/AOT-compilable like a release build.
        // -Pminis.perfDevTools=false removes developer instrumentation while
        // retaining a profileable build for measuring ordinary app work.
        // Same signing config as release, so it installs in place.
        create("perf") {
            initWith(getByName("debug"))
            isDebuggable = false
            isProfileable = true
            matchingFallbacks += listOf("debug")
            val perfDevTools = providers.gradleProperty("minis.perfDevTools")
                .map { it.toBooleanStrict() }.getOrElse(true)
            buildConfigField("boolean", "DEV_TOOLS", perfDevTools.toString())
            signingConfig = releaseSigning
        }
        release {
            // [OpenMinis#363] Produce native-debug-symbols.zip alongside the
            // APK so a stripped release .so can still be symbolicated after
            // the fact (`ndk-stack -sym`, or upload to Play Console). Without
            // it every native frame in a field report is a bare PC and the
            // unstripped objects only exist inside the build tree of whoever
            // happened to compile it.
            //
            // NOT `keepDebugSymbols` (the old doNotStrip): that ships the
            // symbols INSIDE the APK and would add tens of MB to a package
            // that already carries libgojni.so and libonnxruntime.so. The zip
            // is a build artifact to archive, not payload for the device.
            ndk {
                debugSymbolLevel = "FULL"
            }
            isMinifyEnabled = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
            signingConfig = releaseSigning
            // [FEAT-261115-06] Statistics channel of a release build.
            val statsChannel = if (defaultConfig.versionName.orEmpty().contains("-beta")) "beta" else "release"
            buildConfigField("String", "STATS_CHANNEL", "\"$statsChannel\"")
            // [FEAT-261115-12] The dev-only short interval never reaches a release build.
            buildConfigField("String", "STATS_NEXT_AFTER", "\"\"")
        }
    }

    // [T15-channels] Where a build is distributed. Same applicationId, same
    // signing and same versionCode for both, so either installs over the other.
    // - github: the APK attached to GitHub Releases. Checks for updates on its
    //   own (ON_START, throttled) and shows the update badges.
    // - store: the app-store build (AAB). Never checks on its own and never
    //   shows a badge; About's manual "Check for Updates" still works and
    //   downloads + installs from GitHub like the github build.
    // IN_APP_INSTALL gates the download-and-install step. It is true for both
    // today; Google Play forbids self-installing APKs, so a Play listing would
    // flip it to false for `store` (show the release page instead).
    // `github` is the default flavor: plain assembleDebug / installDebug /
    // testDebugUnitTest keep meaning the build everyone already uses (see the
    // aliases after this block).
    flavorDimensions += "distribution"
    productFlavors {
        create("github") {
            dimension = "distribution"
            isDefault = true
            buildConfigField("boolean", "SELF_UPDATE", "true")
            buildConfigField("boolean", "AUTO_UPDATE_CHECK", "true")
            buildConfigField("boolean", "IN_APP_INSTALL", "true")
        }
        create("store") {
            dimension = "distribution"
            buildConfigField("boolean", "SELF_UPDATE", "true")
            buildConfigField("boolean", "AUTO_UPDATE_CHECK", "false")
            buildConfigField("boolean", "IN_APP_INSTALL", "true")
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = "17"
    }

    buildFeatures {
        compose = true
        buildConfig = true
    }

    androidResources {
        noCompress += listOf("tar.gz", "proot-aarch64")
    }

    testOptions {
        unitTests.isReturnDefaultValues = true
    }

    // [T-android-downgrade-compat] MigrationTestHelper loads the exported
    // schema JSON from the TEST APK's assets, not from the project directory —
    // without this it fails with "Cannot find the schema file in the assets
    // folder" no matter that the files exist on disk.
    sourceSets {
        getByName("androidTest") {
            assets.srcDirs("$projectDir/schemas")
        }
        // perf shares the debug-only assets (debug-server skill bundle).
        getByName("perf") {
            assets.srcDirs("$projectDir/src/debug/assets")
        }
    }

    lint {
        // AGP 8.x ships a NonNullableMutableLiveData detector that throws
        // IncompatibleClassChangeError on Kotlin source during
        // lintVitalAnalyzeRelease, regardless of whether the project uses
        // LiveData (this project does not). The crash happens in the
        // detector's dispatch phase — before the configured `disable` list
        // is consulted — so disabling the rule alone is not enough.
        // checkReleaseBuilds=false skips lintVitalAnalyzeRelease entirely;
        // debug-build lint coverage is unaffected. Re-enable once AGP ships
        // a fixed detector (tracked at issuetracker.google.com/388538014).
        checkReleaseBuilds = false
        disable += "NonNullableMutableLiveData"
    }
}

// [T15-channels] Keep the flavorless task names and APK paths working.
// Adding the `distribution` dimension renames every variant (debug ->
// githubDebug), and scripts and docs drive the build with :app:assembleDebug,
// :app:installDebug, :app:testDebugUnitTest --tests '…' and
// app/build/outputs/apk/debug/app-debug.apk.
// - The store flavor only ships as a release AAB, so its debug and perf
//   variants are off unless -Pminis.storeDev=true (to try the store
//   behaviour on a device with installStoreDebug). That keeps the
//   aggregate assembleDebug / assemblePerf building ONE variant, not two.
// - assembleRelease is narrowed to the github APK (bundleStoreRelease builds
//   the store AAB explicitly).
// - installDebug / installPerf / installRelease are aliases for the github
//   variants; AGP only creates them when there are no flavors.
// - testDebugUnitTest is a real Test task over the githubDebug unit-test
//   classpath, so `--tests` filtering works and results still land in
//   build/test-results/testDebugUnitTest.
// - The github APKs are also copied to their pre-flavor paths
//   (outputs/apk/<type>/app-<type>.apk); the flavored originals stay at
//   outputs/apk/github/<type>/app-github-<type>.apk.
val storeDevVariants = providers.gradleProperty("minis.storeDev").map { it.toBoolean() }.getOrElse(false)
androidComponents {
    beforeVariants(selector().withFlavor("distribution" to "store")) { variant ->
        if (variant.buildType != "release" && !storeDevVariants) variant.enable = false
    }
}
for (buildType in listOf("debug", "release", "perf")) {
    val cap = buildType.replaceFirstChar { it.uppercase() }
    val copyLegacy = tasks.register<Copy>("copyGithub${cap}ApkToLegacyPath") {
        from(layout.buildDirectory.dir("outputs/apk/github/$buildType")) {
            include("app-github-$buildType.apk")
            rename { "app-$buildType.apk" }
        }
        into(layout.buildDirectory.dir("outputs/apk/$buildType"))
    }
    tasks.matching { it.name == "assembleGithub$cap" || it.name == "packageGithub$cap" }
        .configureEach { finalizedBy(copyLegacy) }
    tasks.register("install$cap") {
        group = "install"
        description = "Installs the github $buildType build (alias of installGithub$cap)."
        dependsOn("installGithub$cap")
    }
}
afterEvaluate {
    // AGP wires the aggregate after the build script's own configuration, so
    // narrowing it has to wait until then.
    tasks.named("assembleRelease") { setDependsOn(listOf("assembleGithubRelease")) }
    val githubUnitTests = tasks.named<Test>("testGithubDebugUnitTest")
    tasks.register<Test>("testDebugUnitTest") {
        group = "verification"
        description = "Runs the githubDebug unit tests (pre-flavor name; supports --tests)."
        testClassesDirs = githubUnitTests.get().testClassesDirs
        classpath = githubUnitTests.get().classpath
        jvmArgs(githubUnitTests.get().jvmArgs ?: emptyList<String>())
        systemProperties(githubUnitTests.get().systemProperties)
        maxHeapSize = githubUnitTests.get().maxHeapSize
    }
}

// [T-android-downgrade-compat] Room needs an explicit output directory once
// `exportSchema = true`. The generated JSON is COMMITTED: it is what
// MigrationTestHelper replays to prove every upgrade — and every no-op
// downgrade — still produces the schema the entities expect. Without it the
// migration chain has no automated check and only a real device install can
// catch a break.
ksp {
    arg("room.schemaLocation", "$projectDir/schemas")
}

// [T-bash-on-demand] Keep the shared bashism rule table / test vectors as a
// SINGLE source of truth (src/shared/bashism) — copy into assets at build
// time instead of committing duplicate JSON. iOS references the same files as
// bundle resources. Runs before every asset merge so debug/release stay fresh.
val copyBashismRules by tasks.registering(Copy::class) {
    from(rootProject.file("../shared/bashism")) {
        include("bashism_rules.json", "bashism_test_vectors.json")
    }
    into(layout.projectDirectory.dir("src/main/assets/bashism"))
}
tasks.matching { it.name.startsWith("merge") && it.name.endsWith("Assets") }
    .configureEach { dependsOn(copyBashismRules) }
tasks.named("preBuild") { dependsOn(copyBashismRules) }

// [T-android-debugserver-skill] Stage the debug-server skill + an Android
// reference client into the DEBUG-ONLY asset source set, so the debug server
// can serve them over GET /skill (mirrors the iOS "Generate Debug Skill" build
// phase). Single source of truth stays .claude/skills/debug-server/.
//
// Wired to DEBUG asset merges only: src/debug/assets never reaches a release
// APK, so the tooling docs can't ship to users. `assets` is also declared as an
// output so Gradle re-runs this when the skill changes but skips it otherwise.
val stageDebugSkillAssets by tasks.registering(Exec::class) {
    val script = rootProject.file("../../scripts/gen_debug_skill_android.sh")
    val skillDir = rootProject.file("../../.claude/skills/debug-server")
    onlyIf { script.exists() }
    // Declare the inputs only when they exist. `.optional()` covers an unset
    // property, not a path that is absent: Gradle validates inputs before it
    // consults onlyIf, so a missing skill dir fails the build outright. The
    // public mirror has neither the script nor .claude/skills, and must still
    // build.
    if (skillDir.isDirectory) inputs.dir(skillDir)
    if (script.isFile) inputs.file(script)
    outputs.dir(layout.projectDirectory.dir("src/debug/assets/debug-skill"))
    commandLine("bash", script.absolutePath)
}
tasks.matching { it.name.startsWith("merge") && it.name.endsWith("Assets") && (it.name.contains("Debug") || it.name.contains("Perf")) }
    .configureEach { dependsOn(stageDebugSkillAssets) }

// [T-android-about-build-date] Stamp the build time into the APK so About can
// show "Built yyyy-MM-dd HH:mm:ss", like iOS. versionName/versionCode are
// static across rebuilds, so without it an install that silently didn't
// replace the app looks identical to one that did.
//
// An asset, not a BuildConfig field: BuildConfig constants are inlined into
// every class that reads BuildConfig, so a value that changes on every build
// would defeat incremental Kotlin compilation. A generated asset only re-runs
// the asset merge. The task never counts as up to date, so the stamp is the
// time of the build that produced the APK.
abstract class WriteBuildInfoTask : DefaultTask() {
    @get:OutputDirectory
    abstract val outputDir: DirectoryProperty

    /** [T-android-jankdiag] Repository root, for the commit stamp. */
    @get:Internal
    abstract val repoDir: DirectoryProperty

    @TaskAction
    fun write() {
        val file = outputDir.file("build_info/build_time.txt").get().asFile
        file.parentFile.mkdirs()
        file.writeText(System.currentTimeMillis().toString())
        // [T-android-jankdiag] The commit the APK came from, "-dirty" when the
        // Android sources had uncommitted changes (Gradle builds the working
        // tree, not the commit), so a field log names exactly what was built.
        fun git(vararg args: String): String = runCatching {
            val p = ProcessBuilder(listOf("git") + args).directory(repoDir.get().asFile).redirectErrorStream(true).start()
            p.inputStream.bufferedReader().readText().trim().also { p.waitFor() }
        }.getOrDefault("")
        val head = git("rev-parse", "--short=9", "HEAD").ifEmpty { "unknown" }
        val dirty = git("status", "--porcelain", "--untracked-files=no", "--", "src/android").isNotEmpty()
        outputDir.file("build_info/commit.txt").get().asFile.writeText(if (dirty) "$head-dirty" else head)
    }
}
// [FEAT-261103-02] Pack the Minis manual into the minis-manual.zip asset that
// MinisManual unpacks to /var/minis/docs. [DOC-261106-03] The source is the
// Android cut in src/android/manual, which scripts/manual/gen_manual.py writes
// and checks (like the Windows cut and the iOS payload), not the shared
// union in src/shared/manual: that also holds the apple-*/windows-* pages and
// <!--@platform--> passages for other platforms, which the model then read.
// Its VERSION is replaced by a stamp of the manual version, the app version and a content hash, also written to
// minis-manual.version; the app reinstalls the manual whenever the stamp it
// finds on disk differs. Entries are sorted with a fixed timestamp, so an
// unchanged manual packs to the same bytes. No source directory: no assets,
// and the app leaves an installed manual alone.
abstract class PackMinisManualTask : DefaultTask() {
    @get:InputFiles
    @get:PathSensitive(PathSensitivity.RELATIVE)
    abstract val sources: ConfigurableFileCollection

    @get:Internal
    abstract val sourceRoot: DirectoryProperty

    @get:Input
    abstract val appVersion: Property<String>

    @get:OutputDirectory
    abstract val outputDir: DirectoryProperty

    @TaskAction
    fun pack() {
        val out = outputDir.get().asFile
        out.deleteRecursively()
        out.mkdirs()
        val root = sourceRoot.get().asFile
        if (!root.isDirectory) {
            logger.warn("Minis manual: ${root.path} not found, the APK carries no manual")
            return
        }
        // Dot-files (.DS_Store, editor droppings) are not manual pages.
        val files = root.walkTopDown()
            .onEnter { it == root || !it.name.startsWith(".") }
            .filter { it.isFile && !it.name.startsWith(".") }
            .map { it.relativeTo(root).invariantSeparatorsPath to it }
            .sortedBy { it.first }
            .toList()
        val digest = MessageDigest.getInstance("SHA-256")
        for ((path, f) in files) {
            digest.update(path.toByteArray()); digest.update(0)
            digest.update(f.readBytes()); digest.update(0)
        }
        val hash = digest.digest().joinToString("") { "%02x".format(it) }.take(12)
        val manualVersion = File(root, "VERSION").takeIf { it.isFile }?.readText()?.lineSequence()?.firstOrNull()?.trim()
            ?.takeIf { it.isNotEmpty() } ?: "dev"
        val stamp = "manual=$manualVersion app=${appVersion.get()} content=$hash"

        // The zip epoch, as a local DOS time so the bytes do not depend on the
        // build machine's time zone.
        val fixedTime = LocalDateTime.of(1980, 1, 1, 0, 0)
        ZipOutputStream(File(out, "minis-manual.zip").outputStream().buffered()).use { zip ->
            fun put(name: String, bytes: ByteArray) {
                zip.putNextEntry(ZipEntry(name).apply { timeLocal = fixedTime })
                zip.write(bytes)
                zip.closeEntry()
            }
            for ((path, f) in files) if (path != "VERSION") put(path, f.readBytes())
            put("VERSION", (stamp + "\n").toByteArray())
        }
        File(out, "minis-manual.version").writeText(stamp + "\n")
    }
}

androidComponents {
    onVariants { variant ->
        val cap = variant.name.replaceFirstChar { it.uppercase() }
        val task = tasks.register<WriteBuildInfoTask>("write${cap}BuildInfo") {
            outputs.upToDateWhen { false }
            repoDir.set(rootProject.layout.projectDirectory.dir("../.."))
        }
        variant.sources.assets?.addGeneratedSourceDirectory(task, WriteBuildInfoTask::outputDir)
        // -PminisManualDir=<dir> packs another directory (a trial manual) instead.
        val manualRoot = (findProperty("minisManualDir") as String?)?.let { layout.projectDirectory.dir(it) }
            ?: rootProject.layout.projectDirectory.dir("manual")
        val manualTask = tasks.register<PackMinisManualTask>("pack${cap}MinisManual") {
            sourceRoot.set(manualRoot)
            sources.from(fileTree(manualRoot))
            appVersion.set("${android.defaultConfig.versionName}(${android.defaultConfig.versionCode})")
        }
        variant.sources.assets?.addGeneratedSourceDirectory(manualTask, PackMinisManualTask::outputDir)
    }
}

dependencies {
    // Compose BOM
    val composeBom = platform("androidx.compose:compose-bom:2025.09.00")
    implementation(composeBom)
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-extended")

    // [T-android-tablet-split] Adaptive list-detail layout for tablets/large
    // windows. Version pinned explicitly rather than left to the BOM: the
    // 2025.09.00 BOM does not manage the material3.adaptive group at all, so
    // an unversioned coordinate fails to resolve.
    //
    // 1.2.0, not the newer 1.3.0: 1.3.0 hard-requires compileSdk 37 AND
    // Android Gradle Plugin 9.1.0, and this module is on compileSdk 36 /
    // AGP 8.7.3 — it fails at configuration time, not with a warning. Moving
    // either is a separate, much larger change. 1.2.0 is stable and carries
    // NavigableListDetailPaneScaffold, which is all this needs.
    //
    // The adaptive-navigation3 artifact is NOT used — still alpha, and would
    // require migrating off classic Navigation Compose.
    implementation("androidx.compose.material3:material3-window-size-class")
    implementation("androidx.compose.material3.adaptive:adaptive:1.2.0")
    implementation("androidx.compose.material3.adaptive:adaptive-layout:1.2.0")
    implementation("androidx.compose.material3.adaptive:adaptive-navigation:1.2.0")
    implementation("androidx.compose.ui:ui")
    // [T-android-jankdiag] ProfileVerifier (ART compile state in the jank log).
    // Already in the APK through Compose at this version; declared to compile against it.
    implementation("androidx.profileinstaller:profileinstaller:1.4.0")
    implementation("androidx.compose.ui:ui-tooling-preview")
    debugImplementation("androidx.compose.ui:ui-tooling")

    // Core
    implementation("androidx.core:core-ktx:1.15.0")
    implementation("androidx.lifecycle:lifecycle-runtime-ktx:2.8.7")
    implementation("androidx.lifecycle:lifecycle-viewmodel-compose:2.8.7")
    // ProcessLifecycleOwner — used by XAIOAuthManager to detect Custom
    // Tab dismissal (T-xai-oauth-stop-resume port iOS d1dbdd5d).
    implementation("androidx.lifecycle:lifecycle-process:2.8.7")
    implementation("androidx.activity:activity-compose:1.9.3")
    implementation("androidx.exifinterface:exifinterface:1.3.7")

    // Navigation
    implementation("androidx.navigation:navigation-compose:2.8.5")

    // Room
    implementation("androidx.room:room-runtime:2.6.1")
    implementation("androidx.room:room-ktx:2.6.1")
    ksp("androidx.room:room-compiler:2.6.1")

    // DataStore
    implementation("androidx.datastore:datastore-preferences:1.1.1")

    // Security (EncryptedSharedPreferences)
    implementation("androidx.security:security-crypto:1.1.0-alpha06")

    // OkHttp
    // [T-android-vad] Silero v5 VAD (ONNX Runtime + WebRTC APM). The Android
    // build of the exact library iOS uses via SPM, from the same author, so
    // both platforms share one model and one set of thresholds. Carries
    // native .so payloads for ONNX Runtime and the APM — see the abiFilters
    // note in `ndk`; we ship arm64-v8a only.
    implementation("com.github.helloooideeeeea:RealTimeCutVADLibraryForAndroid:1.0.5@aar")

    // rclone, via its official gomobile binding, for backup destinations
    // (SMB / WebDAV / SFTP / S3 / FTP). Build it with
    // `deps/build_rclone_android.sh` — the .aar is a build artifact under
    // app/libs/, not a checked-in binary. Backends are decided by
    // deps/rclone-mobile/backends/backends.go, shared with the iOS build.
    implementation(group = "", name = "rclone", ext = "aar")

    implementation("com.squareup.okhttp3:okhttp:4.12.0")
    implementation("com.squareup.okhttp3:okhttp-sse:4.12.0")

    // Kotlinx Serialization
    implementation("org.jetbrains.kotlinx:kotlinx-serialization-json:1.7.3")

    // Coil (image loading)
    implementation("io.coil-kt:coil-compose:2.7.0")

    // Markdown rendering (mikepenz multiplatform-markdown-renderer)
    implementation("com.mikepenz:multiplatform-markdown-renderer-android:0.33.0")
    implementation("com.mikepenz:multiplatform-markdown-renderer-m3-android:0.33.0")

    // Chrome Custom Tabs (in-app browser for OAuth)
    implementation("androidx.browser:browser:1.8.0")

    // T-pwa-1: WebViewAssetLoader serves pinned PWA HTML under
    // https://appassets.androidplatform.net/ inside PwaActivity, so
    // sibling CSS/JS resolve against the file's parent dir without
    // granting WebView raw file:// access.
    implementation("androidx.webkit:webkit:1.12.1")

    // Drag-to-reorder for LazyColumn
    implementation("sh.calvin.reorderable:reorderable:2.4.0")

    // Coroutines
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.9.0")

    // T283: ACRA — local crash report capture. acra-core only (no http
    // sender, no network permission). CrashFileSender writes reports to
    // filesDir/logs/ where LogManagementScreen surfaces them.
    implementation("ch.acra:acra-core:5.12.0")

    // T322: Shizuku SDK — offloads privileged Android system APIs (PackageManager,
    // PermissionManager, ActivityManager, AppOps, IInputManager, …) through a
    // user-installed Shizuku app running as adb shell (uid=2000) or root. The CLI
    // surface `android-shizuku-cli` is a NativeOffloadHandler that forwards argv into
    // these hidden APIs via Shizuku's binder. `api` provides the manager binder
    // proxy + permission flow, `provider` registers the in-process content
    // provider that hosts the user-app side of the binder.
    //
    // [T-android-privileged-backend] AXManager (Axeron) needs NO extra
    // dependency: its server is a drop-in Shizuku-protocol implementation that
    // `sendBinder`s into the standard `<applicationId>.shizuku` ShizukuProvider
    // (verified against the installed APK). AxeronBackend therefore rides the
    // same `rikka.shizuku.Shizuku` client + provider declared above. The
    // earlier Axeron-API SDK route was dropped — it duplicated the
    // `moe.shizuku.*` classes (AGP checkDuplicateClasses failure) and pulled an
    // incompatible androidx.core / minSdk for zero added capability.
    implementation("dev.rikka.shizuku:api:13.1.5")
    implementation("dev.rikka.shizuku:provider:13.1.5")

    // Testing — JVM unit tests
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.jetbrains.kotlinx:kotlinx-coroutines-test:1.9.0")
    testImplementation("com.squareup.okhttp3:mockwebserver:4.12.0")
    testImplementation("org.json:json:20231013")
    // [T-android-search-visible-only] Runs the session-search SQL (SQLite JSON functions)
    // against a real SQLite in JVM tests; the same driver Room's compiler already uses.
    testImplementation("org.xerial:sqlite-jdbc:3.41.2.2")
    testImplementation("org.robolectric:robolectric:4.17")

    // Testing — Instrumented (on-device) tests
    // [T-android-downgrade-compat] MigrationTestHelper replays the committed
    // schema json to prove every migration — upgrade AND the no-op downgrade —
    // still lands on the schema the entities expect.
    androidTestImplementation("androidx.room:room-testing:2.6.1")
    androidTestImplementation("androidx.test:runner:1.6.2")
    androidTestImplementation("androidx.test:rules:1.6.1")
    androidTestImplementation("androidx.test.ext:junit:1.2.1")
    androidTestImplementation("org.jetbrains.kotlinx:kotlinx-coroutines-test:1.9.0")
    androidTestImplementation("junit:junit:4.13.2")
}

// [CHORE-261115-04] Signing-key rotation (APK Signature Scheme v3), OFF by
// default. With MINIS_SIGNING_ROTATION=1 every assemble*Release APK is
// re-signed after the build:
//   - v1 + v2 with the original key (MINIS_KEYSTORE_PATH / _PASSWORD /
//     MINIS_KEY_ALIAS): what Android 8.x (API 26-27) verifies, and the key
//     every published build so far carries;
//   - v3 with the new key (MINIS_KEYSTORE_V2_PATH / _PASSWORD /
//     MINIS_KEY_V2_ALIAS) and the proof-of-rotation MINIS_SIGNING_LINEAGE
//     (old -> new), used from API 28 (--rotation-min-sdk-version 28).
// AGP's signingConfig has no lineage support, hence apksigner. Rotation is
// one way: a device that installed a rotated build refuses later builds
// signed with the old key alone. Without the variable nothing here runs and
// the build is exactly as before (open-source builds never set it); with it
// set but incomplete the build fails instead of silently signing old-only.
if (System.getenv("MINIS_SIGNING_ROTATION") == "1") {
    val env = { name: String -> System.getenv(name).orEmpty() }
    val required = listOf(
        "MINIS_KEYSTORE_PATH", "MINIS_KEYSTORE_PASSWORD",
        "MINIS_KEYSTORE_V2_PATH", "MINIS_KEYSTORE_V2_PASSWORD", "MINIS_SIGNING_LINEAGE",
    )
    val missing = required.filter { env(it).isEmpty() }
    if (missing.isNotEmpty()) throw GradleException("MINIS_SIGNING_ROTATION=1 but not set: $missing")
    listOf("MINIS_KEYSTORE_PATH", "MINIS_KEYSTORE_V2_PATH", "MINIS_SIGNING_LINEAGE").forEach {
        if (!file(env(it)).isFile) throw GradleException("MINIS_SIGNING_ROTATION=1 but $it is not a file")
    }
    val oldAlias = env("MINIS_KEY_ALIAS").ifEmpty { "minis" }
    val newAlias = env("MINIS_KEY_V2_ALIAS").ifEmpty { "minis" }
    val apksigner = android.sdkDirectory.resolve("build-tools/${android.buildToolsVersion}/apksigner")
    val apkRoot = layout.buildDirectory.dir("outputs/apk")
    tasks.matching { Regex("assemble\\w*Release").matches(it.name) }.configureEach {
        val flavor = name.removePrefix("assemble").removeSuffix("Release").replaceFirstChar { it.lowercase() }
        doLast {
            val root = apkRoot.get().asFile
            val apks = root.walkTopDown()
                .filter { it.isFile && it.extension == "apk" && it.parentFile.name == "release" }
                .filter { flavor.isEmpty() || it.parentFile.parentFile.name == flavor }
                .toList()
            if (apks.isEmpty()) throw GradleException("signing rotation: no release APK under $root for '$name'")
            for (apk in apks) {
                val out = File(apk.parentFile, apk.name + ".rotated")
                val cmd = listOf(
                    apksigner.absolutePath, "sign",
                    "--in", apk.absolutePath, "--out", out.absolutePath,
                    "--v1-signing-enabled", "true", "--v2-signing-enabled", "true", "--v3-signing-enabled", "true",
                    "--v4-signing-enabled", "false",
                    "--rotation-min-sdk-version", "28",
                    "--lineage", env("MINIS_SIGNING_LINEAGE"),
                    "--ks", env("MINIS_KEYSTORE_PATH"), "--ks-key-alias", oldAlias, "--ks-pass", "env:MINIS_KEYSTORE_PASSWORD",
                    "--next-signer",
                    "--ks", env("MINIS_KEYSTORE_V2_PATH"), "--ks-key-alias", newAlias, "--ks-pass", "env:MINIS_KEYSTORE_V2_PASSWORD",
                )
                val p = ProcessBuilder(cmd).redirectErrorStream(true).start()
                val log = p.inputStream.bufferedReader().readText()
                if (p.waitFor() != 0) {
                    out.delete()
                    throw GradleException("signing rotation failed for ${apk.name}: ${log.lines().firstOrNull { it.isNotBlank() }}")
                }
                if (!out.renameTo(apk)) {
                    apk.delete()
                    if (!out.renameTo(apk)) throw GradleException("signing rotation: could not replace ${apk.name}")
                }
                logger.lifecycle("signing rotation: ${apk.name} - v1/v2 original key, v3 new key from API 28, lineage embedded")
            }
        }
    }
}
