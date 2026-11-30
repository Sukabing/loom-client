import groovy.json.JsonSlurper

plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val fcmConfigPath = providers.environmentVariable("LOOM_FCM_GOOGLE_SERVICES_JSON").orNull?.takeIf { it.isNotBlank() }
val firebaseResources = fcmConfigPath?.let { path ->
    val config = JsonSlurper().parse(file(path)) as Map<*, *>
    val project = config["project_info"] as Map<*, *>
    val client = (config["client"] as List<*>).filterIsInstance<Map<*, *>>().single { item ->
        val info = item["client_info"] as Map<*, *>
        (info["android_client_info"] as Map<*, *>)["package_name"] == "dev.loom.chat"
    }
    val info = client["client_info"] as Map<*, *>
    val api = (client["api_key"] as List<*>).first() as Map<*, *>
    mapOf(
        "google_app_id" to info["mobilesdk_app_id"],
        "google_api_key" to api["current_key"],
        "gcm_defaultSenderId" to project["project_number"],
        "project_id" to project["project_id"],
    ).mapValues { (_, value) ->
        require(value is String && value.isNotBlank()) { "Invalid Firebase Android configuration" }
        value
    }
}

val xiaomiAar = providers.environmentVariable("LOOM_XIAOMI_AAR").orNull?.takeIf { it.isNotBlank() }
val xiaomiAppId = providers.environmentVariable("LOOM_XIAOMI_APP_ID").orNull.orEmpty()
val xiaomiAppKey = providers.environmentVariable("LOOM_XIAOMI_APP_KEY").orNull.orEmpty()
if (xiaomiAar != null && firebaseResources == null) {
    require(file(xiaomiAar).isFile && xiaomiAppId.isNotBlank() && xiaomiAppKey.isNotBlank()) {
        "Xiaomi system push requires a local AAR, AppId and AppKey"
    }
}

val releaseKeystore = providers.environmentVariable("LOOM_ANDROID_KEYSTORE").orNull
val releaseStorePassword = providers.environmentVariable("LOOM_ANDROID_STORE_PASSWORD").orNull
val releaseKeyAlias = providers.environmentVariable("LOOM_ANDROID_KEY_ALIAS").orNull
val releaseKeyPassword = providers.environmentVariable("LOOM_ANDROID_KEY_PASSWORD").orNull
if (releaseKeystore != null) {
    require(file(releaseKeystore).isFile &&
        listOf(releaseStorePassword, releaseKeyAlias, releaseKeyPassword).all { !it.isNullOrBlank() }) {
        "Loom Android release signing requires a keystore, store password, alias and key password"
    }
}

android {
    namespace = "dev.loom.chat"
    sourceSets.getByName("main").java.srcDir(
        when {
            firebaseResources != null -> "src/fcm/kotlin"
            xiaomiAar != null -> "src/xiaomi/kotlin"
            else -> "src/noPush/kotlin"
        }
    )
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_11
        targetCompatibility = JavaVersion.VERSION_11
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_11.toString()
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "dev.loom.chat"
        manifestPlaceholders["loomXiaomiEnabled"] = (xiaomiAar != null && firebaseResources == null).toString()
        firebaseResources?.forEach { (key, value) -> resValue("string", key, value) }
        manifestPlaceholders["loomXiaomiAppId"] = "literal:$xiaomiAppId"
        manifestPlaceholders["loomXiaomiAppKey"] = "literal:$xiaomiAppKey"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    if (releaseKeystore != null) {
        signingConfigs.create("loomRelease") {
            storeFile = file(releaseKeystore)
            storePassword = releaseStorePassword
            keyAlias = releaseKeyAlias
            keyPassword = releaseKeyPassword
        }
    }

    buildTypes {
        release {
            // Keep local release-mode testing available without a distribution key.
            signingConfig = signingConfigs.getByName(if (releaseKeystore == null) "debug" else "loomRelease")
        }
    }
}

flutter {
    source = "../.."
}

dependencies {
    if (firebaseResources != null) {
        implementation("com.google.firebase:firebase-messaging:24.1.2")
    } else if (xiaomiAar != null) {
        implementation(files(xiaomiAar))
    }
}
