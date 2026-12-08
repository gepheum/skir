rootProject.name = "skir-rpc"

if (file("../kotlin/build.gradle.kts").exists()) {
    includeBuild("../kotlin")
}
