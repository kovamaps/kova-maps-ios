import java.util.Properties

plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.android)
    alias(libs.plugins.kotlin.compose)
    alias(libs.plugins.kotlin.serialization)
}

// Secrets live in android/local.properties (git-ignored). See local.properties.example.
// Every value is optional: a missing key switches that feature off instead of breaking the build.
val localProperties = Properties().apply {
    val file = rootProject.file("local.properties")
    if (file.exists()) file.inputStream().use { load(it) }
}

// Release versioning lives in android/version.properties and is bumped only by scripts/release.sh.
// versionName = the shared Kova semantic version (MAJOR.MINOR.PATCH), the same on iOS, Android, web and Tower.
// versionCode = the Android build number: starts at 1, goes up by one with every release build and
// never resets, including when versionName changes.
val versionProps = Properties().apply { rootProject.file("version.properties").inputStream().use { load(it) } }
val kovaVersionName: String = versionProps.getProperty("versionName")
val kovaVersionCode: Int = versionProps.getProperty("build").toInt().also { require(it >= 1) { "build must be 1 or more" } }

fun secret(name: String): String =
    (localProperties.getProperty(name) ?: System.getenv(name) ?: "").trim()

// Everything below ends up readable in the APK: ClientKeys (buildSrc, with its own tests)
// stops the build if a server credential is put where a client key goes.
fun clientSafe(name: String): String = ClientKeys.check(name, secret(name))

android {
    namespace = "com.kovamaps.android"
    compileSdk = 35

    defaultConfig {
        applicationId = "com.kovamaps.android"
        minSdk = 26
        targetSdk = 35
        versionCode = kovaVersionCode
        versionName = kovaVersionName

        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"

        // The Maps SDK for Android key, and the only Google key in the app: the manifest's
        // com.google.android.geo.API_KEY. Anything in an APK can be read, so in Cloud Console it
        // must be restricted to this package + signing SHA-1s and to Maps SDK for Android only
        // (docs/android-app-links.md). Places, Routes and Gemini go through the Supabase
        // `google` function and need no key here.
        manifestPlaceholders["MAPS_API_KEY"] = clientSafe("MAPS_API_KEY")
        buildConfigField("String", "SUPABASE_URL", "\"${clientSafe("SUPABASE_URL")}\"")
        buildConfigField("String", "SUPABASE_ANON_KEY", "\"${clientSafe("SUPABASE_ANON_KEY")}\"")
        // Mapbox web services only (lanes and matched speed limits); the map itself is Google's.
        buildConfigField("String", "MAPBOX_ACCESS_TOKEN", "\"${clientSafe("MAPBOX_ACCESS_TOKEN")}\"")
    }

    // Release signing reads ~/.kova/keystore.properties (outside the repo) or KOVA_KEYSTORE_PROPERTIES.
    val keystoreProps = Properties().apply {
        val path = System.getenv("KOVA_KEYSTORE_PROPERTIES") ?: "${System.getProperty("user.home")}/.kova/keystore.properties"
        val file = File(path)
        if (file.exists()) file.inputStream().use { load(it) }
    }
    signingConfigs {
        if (keystoreProps.getProperty("storeFile") != null) {
            create("release") {
                storeFile = File(keystoreProps.getProperty("storeFile"))
                storePassword = keystoreProps.getProperty("storePassword")
                keyAlias = keystoreProps.getProperty("keyAlias")
                keyPassword = keystoreProps.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            signingConfigs.findByName("release")?.let { signingConfig = it }
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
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
    packaging {
        resources {
            excludes += "/META-INF/{AL2.0,LGPL2.1}"
            excludes += "/META-INF/INDEX.LIST"
            excludes += "/META-INF/io.netty.versions.properties"
        }
    }
    testOptions {
        unitTests.isReturnDefaultValues = true
        unitTests.isIncludeAndroidResources = true
    }
}

dependencies {
    implementation(libs.androidx.core.ktx)
    implementation(libs.androidx.lifecycle.runtime.ktx)
    implementation(libs.androidx.lifecycle.viewmodel.compose)
    implementation(libs.androidx.lifecycle.runtime.compose)
    implementation(libs.androidx.activity.compose)
    implementation(platform(libs.androidx.compose.bom))
    implementation(libs.androidx.compose.ui)
    implementation(libs.androidx.compose.ui.graphics)
    implementation(libs.androidx.compose.ui.tooling.preview)
    implementation(libs.androidx.compose.material3)
    implementation(libs.androidx.compose.material.icons)
    implementation(libs.androidx.navigation.compose)
    implementation(libs.androidx.datastore.preferences)
    implementation(libs.androidx.browser)
    // Play services pull in Fragment 1.0, which breaks registerForActivityResult.
    implementation(libs.androidx.fragment)
    implementation(libs.androidx.glance)
    implementation(libs.androidx.car.app)
    implementation(libs.androidx.car.app.projected)
    implementation(libs.androidx.glance.material3)

    implementation(libs.maps.compose)
    implementation(libs.play.services.maps)
    implementation(libs.play.services.location)
    implementation(libs.kotlinx.coroutines.android)
    implementation(libs.kotlinx.coroutines.play.services)

    implementation(libs.okhttp)
    implementation(libs.kotlinx.serialization.json)
    implementation(libs.coil.compose)
    implementation(libs.androidx.profileinstaller)

    implementation(libs.supabase.postgrest)
    implementation(libs.supabase.auth)
    implementation(libs.supabase.functions)
    implementation(libs.ktor.client.okhttp)

    testImplementation(libs.junit)
    testImplementation(libs.kotlinx.coroutines.test)
    testImplementation(libs.androidx.car.app.testing)
    testImplementation(libs.robolectric)
    testImplementation(libs.androidx.test.core)
    testImplementation(libs.ktor.client.mock)
    androidTestImplementation(libs.androidx.junit)
    androidTestImplementation(libs.androidx.espresso.core)
    androidTestImplementation(platform(libs.androidx.compose.bom))
    debugImplementation(libs.androidx.compose.ui.tooling)
    debugImplementation(libs.androidx.compose.ui.test.manifest)
}

// Every release APK and AAB is scanned for server credentials as it is made, so a build that
// publishes or installs one cannot skip it (scripts/check_release_secrets.py; see
// docs/security-hardening.md). Each output directory has one scan, run after every task that
// writes an archive there (the package* tasks as well as assembleRelease / bundleRelease), and
// installRelease waits for the APK's. The Maps key it allows is the one this build put in the
// manifest. A failing scan fails the build and deletes the archive; no archive to scan fails it too.
val secretScanner = rootProject.layout.projectDirectory.file("scripts/check_release_secrets.py")
val scannedMapsKey = secret("MAPS_API_KEY")
/** Scan task name, the directory it scans, and the tasks that write archives into it. */
data class ReleaseOutput(val scan: String, val directory: Provider<Directory>, val producers: List<String>)
val releaseOutputs = listOf(
    ReleaseOutput("scanAssembleReleaseSecrets", layout.buildDirectory.dir("outputs/apk/release"),
        listOf("packageRelease", "assembleRelease")),
    ReleaseOutput("scanBundleReleaseSecrets", layout.buildDirectory.dir("outputs/bundle/release"),
        listOf("signReleaseBundle", "bundleRelease")),
    // The unsigned bundle packageReleaseBundle writes before signing, which a universal APK is
    // made from without signReleaseBundle running.
    ReleaseOutput("scanPackageReleaseBundleSecrets", layout.buildDirectory.dir("intermediates/intermediary_bundle/release"),
        listOf("packageReleaseBundle")),
    ReleaseOutput("scanUniversalApkReleaseSecrets", layout.buildDirectory.dir("outputs/apk_from_bundle/release"),
        listOf("packageReleaseUniversalApk")),
)
val checkReleaseScanner = tasks.register<ReleaseSecretScan>("checkReleaseScanner") {
    group = "verification"
    description = "Checks that python3 can start before producing a release."
    releaseOutputs.forEach { archiveDirectories.add(it.directory) }
}
tasks.matching { it.name == "preReleaseBuild" }.configureEach { dependsOn(checkReleaseScanner) }
releaseOutputs.forEach { output ->
    val scan = tasks.register<ReleaseSecretScan>(output.scan) {
        group = "verification"
        description = "Fails the build if an archive written by ${output.producers.joinToString()} holds a server credential."
        scanner.set(secretScanner)
        mapsKey.set(scannedMapsKey)
        archiveDirectories.add(output.directory)
        // Never between two producers of the same archive: only after the last one in the build.
        mustRunAfter(tasks.matching { it.name in output.producers })
    }
    tasks.matching { it.name in output.producers }.configureEach { finalizedBy(scan) }
}
// An install pushes the APK to a device: it is scanned first.
tasks.matching { it.name == "installRelease" }.configureEach { dependsOn("scanAssembleReleaseSecrets") }
