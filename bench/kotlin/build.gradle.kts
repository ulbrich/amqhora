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

application {
    applicationName = "bench"
    mainClass.set("BenchKt")
}
