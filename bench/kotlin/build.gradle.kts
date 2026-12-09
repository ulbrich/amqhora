plugins {
    kotlin("jvm") version "2.2.21"
    application
}

repositories {
    mavenCentral()
}

dependencies {
    implementation("io.github.ulbrich:amqhora")
}

kotlin {
    jvmToolchain(21)
}

application {
    applicationName = "bench"
    mainClass.set("BenchKt")
}
