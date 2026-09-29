plugins { kotlin("jvm") version "2.4.0" }
repositories { mavenCentral() }
kotlin { jvmToolchain(17) }
tasks.register<Copy>("runtimeJars") {
    from(configurations.runtimeClasspath)
    into(layout.buildDirectory.dir("runtime"))
}
