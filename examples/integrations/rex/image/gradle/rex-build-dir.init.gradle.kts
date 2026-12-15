// rex-pod: this file is written again at every start while this line is its first line. To change it, copy it to another name.
// Gradle init script for the developer's pod, copied into $GRADLE_USER_HOME/init.d at every start (the pod owns this file), so it
// applies to every build, gradle and ./gradlew alike. It puts each project's build directory on local
// disk under /cache/gradle-build, at the project's own path, instead of <project>/build on S3 Files.
gradle.lifecycle.beforeProject {
    layout.buildDirectory.set(File("/cache/gradle-build" + projectDir.canonicalPath))
}
