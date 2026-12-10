pluginManagement {
    val flutterSdkPath =
        run {
            val properties = java.util.Properties()
            file("local.properties").inputStream().use { properties.load(it) }
            val flutterSdkPath = properties.getProperty("flutter.sdk")
            require(flutterSdkPath != null) { "flutter.sdk not set in local.properties" }
            flutterSdkPath
        }

    includeBuild("$flutterSdkPath/packages/flutter_tools/gradle")

    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}

plugins {
    id("dev.flutter.flutter-plugin-loader") version "1.0.0"
    id("com.android.application") version "8.7.3" apply false
    id("org.jetbrains.kotlin.android") version "1.9.23" apply false
}

include(":app")

// Opt-in local candidate override: the default dependency is the published JitPack
// Telnyx shared module 0.2.10 (see android/build.gradle). When the validation host sets
// `telnyxSharedCandidateRoot`, the exact local KMP checkout substitutes it.
providers.gradleProperty("telnyxSharedCandidateRoot").orNull?.let { candidate ->
    includeBuild(candidate) {
        dependencySubstitution {
            substitute(module("com.github.team-telnyx.telnyx-shared-module:observability-api")).using(project(":modules:observability:api"))
        }
    }
}
