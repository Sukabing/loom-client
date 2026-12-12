allprojects {
    repositories {
        // Use the upstream Flutter engine repository on GitHub runners.
        // Keep the regional mirror for local builds.
        if (System.getenv("GITHUB_ACTIONS") == "true") {
            maven { url = uri("https://storage.googleapis.com/download.flutter.io") }
        } else {
            maven { url = uri("https://storage.flutter-io.cn/download.flutter.io") }
        }
        maven { url = uri("https://maven.aliyun.com/repository/google") }
        maven { url = uri("https://maven.aliyun.com/repository/public") }
        maven { url = uri("https://maven.aliyun.com/repository/gradle-plugin") }
        google()
        mavenCentral()
    }
}

val newBuildDir: Directory = rootProject.layout.buildDirectory.dir("../../build").get()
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
