import com.vanniktech.maven.publish.SonatypeHost

plugins {
    kotlin("jvm") version "2.0.0"
    id("org.jlleitschuh.gradle.ktlint") version "12.1.0"
    id("com.vanniktech.maven.publish") version "0.28.0"
    id("org.jetbrains.dokka") version "1.9.10"
}

group = "build.skir"
version = "0.1.3"

kotlin {
    jvmToolchain(17)
}

repositories {
    mavenCentral()
}

val nettyVersion = "4.1.115.Final"

dependencies {
    api("build.skir:skir-client:1.1.8")
    api("org.jetbrains.kotlinx:kotlinx-coroutines-core:1.10.2")
    implementation("org.jetbrains.kotlinx:kotlinx-serialization-json:1.5.1")
    implementation("com.squareup.okio:okio:3.6.0")
    implementation("io.netty:netty-codec-http2:$nettyVersion")
    implementation("io.netty:netty-codec-http:$nettyVersion")
    implementation("io.netty:netty-handler:$nettyVersion")

    testImplementation(kotlin("test"))
    testImplementation("org.junit.jupiter:junit-jupiter:5.10.0")
    testImplementation("com.google.truth:truth:1.1.5")
}

tasks.test {
    useJUnitPlatform()
}

tasks.dokkaHtml.configure {
    outputDirectory.set(layout.buildDirectory.dir("dokka"))
}

tasks.dokkaJavadoc.configure {
    outputDirectory.set(layout.buildDirectory.dir("docs/javadoc"))
}

tasks.register("generateDocs") {
    description = "Generates all documentation (HTML and Javadoc)"
    group = "documentation"
    dependsOn(tasks.dokkaHtml, tasks.dokkaJavadoc)
}

mavenPublishing {
    coordinates(
        groupId = "build.skir",
        artifactId = "skir-rpc",
        version = project.version.toString(),
    )

    pom {
        name.set("SkirRPC for JVM (Kotlin, Java, Scala)")
        description.set(
            "HTTP/2 and HTTP/1.1 streaming RPC server and client for Skir on the JVM (Kotlin, Java, and Scala) — " +
                "a gRPC alternative built on Netty and kotlinx.coroutines with browser fetch() support and RPC Studio.",
        )
        inceptionYear.set("2026")
        url.set("https://github.com/gepheum/skir")

        licenses {
            license {
                name.set("MIT")
                url.set("https://opensource.org/licenses/MIT")
            }
        }

        developers {
            developer {
                id.set("gepheum")
                name.set("Tyler Fibonacci")
                email.set("gepheum@gmail.com")
            }
        }

        scm {
            url.set("https://github.com/gepheum/skir")
        }
    }

    publishToMavenCentral(SonatypeHost.CENTRAL_PORTAL)
    signAllPublications()
}
