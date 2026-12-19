plugins {
    kotlin("jvm") version "2.2.21"
    application
}

group = "org.amqhora"

repositories {
    mavenCentral()
}

dependencies {
    implementation("org.amqhora:amqhora")
}

kotlin {
    jvmToolchain(21)
}

// The java of the toolchain that compiles the program, for build.sh's wrapper: the program's class files are for
// Java 21, which an older java first on PATH cannot load.
val toolchainJava by tasks.registering {
    val launcher = javaToolchains.launcherFor { languageVersion.set(JavaLanguageVersion.of(21)) }
    val out = layout.buildDirectory.file("toolchain-java.txt")
    outputs.file(out)
    outputs.upToDateWhen { false }
    doLast { out.get().asFile.writeText(launcher.get().executablePath.asFile.absolutePath) }
}

application {
    applicationName = "bench"
    mainClass.set("BenchKt")
}
