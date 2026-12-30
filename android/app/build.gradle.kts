import java.util.Properties

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.plugin.compose")
}

// Created by scripts/make-key.sh and never committed.
val keys = Properties().apply { rootProject.file("keystore.properties").takeIf { it.exists() }?.inputStream()?.use { load(it) } }

val release = Properties().apply { rootProject.file("../version.properties").inputStream().use { load(it) } }

android {
    namespace = "app.tether"
    compileSdk { version = release(37) }
    buildToolsVersion = "36.0.0"
    defaultConfig {
        applicationId = "app.tether.android"
        minSdk = 30
        targetSdk = 36
        versionCode = release.getProperty("code").toInt()
        versionName = release.getProperty("version")
        buildConfigField("String", "PUBLISHED", "\"${release.getProperty("date")}\"")
        // Only debug builds can be pointed at a test server: -PupdateServer=http://127.0.0.1:9100
        buildConfigField("String", "UPDATE_SERVER", "\"\"")
        buildConfigField("String", "NEWS", "\"${release.getProperty("news")}\"")
    }
    signingConfigs {
        if (keys.isNotEmpty()) create("release") {
            storeFile = rootProject.file(keys.getProperty("storeFile"))
            storePassword = keys.getProperty("password")
            keyAlias = "tether"
            keyPassword = keys.getProperty("password")
        }
    }
    buildTypes {
        debug { buildConfigField("String", "UPDATE_SERVER", "\"${findProperty("updateServer") ?: ""}\"") }
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"))
            signingConfig = signingConfigs.findByName("release")
        }
    }
    compileOptions { sourceCompatibility = JavaVersion.VERSION_17; targetCompatibility = JavaVersion.VERSION_17 }
    buildFeatures { compose = true; buildConfig = true }
    packaging { resources.excludes += "/META-INF/**" }
}

dependencies {
    implementation(platform("androidx.compose:compose-bom:2025.06.01"))
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-core")
    implementation("androidx.activity:activity-compose:1.10.1")
    implementation("org.bouncycastle:bcprov-jdk18on:1.79")
    implementation("com.google.zxing:core:3.5.3")
    val camerax = "1.7.0"
    implementation("androidx.camera:camera-camera2:$camerax")
    implementation("androidx.camera:camera-lifecycle:$camerax")
    implementation("androidx.camera:camera-view:$camerax")
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.json:json:20240303")
}
