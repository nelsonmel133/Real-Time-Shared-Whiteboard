// build.gradle.kts uses the Kotlin DSL (as opposed to Groovy's build.gradle).
// This gives us type-safety and IDE autocompletion when configuring the build.

plugins {
    // The Kotlin JVM plugin compiles Kotlin down to JVM bytecode.
    kotlin("jvm") version "1.9.24"
    // kotlinx.serialization plugin generates serializer code at compile time
    // (no runtime reflection needed, unlike Gson/Jackson).
    kotlin("plugin.serialization") version "1.9.24"
    // The Ktor plugin lets us build a runnable "fat jar" with `./gradlew buildFatJar`.
    id("io.ktor.plugin") version "2.3.12"
}

group = "com.whiteboard"
version = "1.0.0"

repositories {
    mavenCentral()
}

// application {} block tells the Ktor plugin which function to run as main().
application {
    mainClass.set("com.whiteboard.ApplicationKt") // "Kt" suffix = the file's compiled class name
}

dependencies {
    // --- Ktor server core ---
    implementation("io.ktor:ktor-server-core-jvm:2.3.12")
    implementation("io.ktor:ktor-server-netty-jvm:2.3.12") // Netty = the underlying HTTP engine

    // --- WebSockets support for the /draw route ---
    implementation("io.ktor:ktor-server-websockets-jvm:2.3.12")

    // --- Content negotiation + JSON serialization ---
    implementation("io.ktor:ktor-server-content-negotiation-jvm:2.3.12")
    implementation("io.ktor:ktor-serialization-kotlinx-json-jvm:2.3.12")

    // --- CORS so a Flutter web build can call the API from a different origin ---
    implementation("io.ktor:ktor-server-cors-jvm:2.3.12")

    // --- Status pages: turns exceptions into clean HTTP error responses ---
    implementation("io.ktor:ktor-server-status-pages-jvm:2.3.12")

    // --- Logging (Ktor requires an SLF4J implementation or it prints warnings) ---
    implementation("ch.qos.logback:logback-classic:1.5.6")

    // --- Test dependencies ---
    testImplementation("io.ktor:ktor-server-tests-jvm:2.3.12")
    testImplementation("org.jetbrains.kotlin:kotlin-test-junit:1.9.24")
}

kotlin {
    jvmToolchain(17) // pins the JVM target version for reproducible builds
}
