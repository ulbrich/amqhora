#!/bin/sh
# Builds the Kotlin benchmark program into out/ (protocol: ../README.md): Gradle's installDist of this project,
# which takes the library from ../../impl/kotlin as an included build, and out/bench, a wrapper that starts the JVM
# with fixed flags (see ../README.md). Uses ../../impl/kotlin/gradlew, so the Gradle version is the library's.
set -eu
cd "$(dirname "$0")"
command -v java >/dev/null 2>&1 || { echo "java is missing" >&2; exit 3; }
gradle=../../impl/kotlin/gradlew
# No daemon, and the Kotlin compiler in the build process, so that no JVM is left running while the benchmark runs.
"$gradle" --quiet --console=plain --no-daemon -Pkotlin.compiler.execution.strategy=in-process -p . installDist toolchainJava
rm -rf out
mkdir -p out
cp -R build/install/bench/lib out/lib
# the JDK 21 Gradle compiled with, not the java first on PATH, which may be older
java=$(cat build/toolchain-java.txt)
cat > out/bench <<SH
#!/bin/sh
# A fixed heap of 2 GiB, set at start (no resizing during the run), G1 as by default, and the class path of the
# installDist output. The JVM is the one the program was built with. JAVA_TOOL_OPTIONS (e.g. a proxy) would make
# the JVM print a note on stderr; it is cleared.
here=\$(dirname "\$0")
unset JAVA_TOOL_OPTIONS
exec "$java" -Xms2g -Xmx2g -XX:+UseG1GC -XX:+AlwaysPreTouch -cp "\$here/lib/*" BenchKt "\$@"
SH
chmod +x out/bench
kotlin=$(ls out/lib | sed -n 's/^kotlin-stdlib-\([0-9.]*\)\.jar$/\1/p' | head -1)
echo "$(env -u JAVA_TOOL_OPTIONS "$java" -version 2>&1 | sed -n 2p | sed "s/ (build.*//"), Kotlin $kotlin" > out/version.txt
