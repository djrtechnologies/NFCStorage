#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
TASK_JAVA_HOME="${TASK_JAVA_HOME:-/Applications/Android Studio.app/Contents/jbr/Contents/Home}"
TASK_TEST_BUILD="$(mktemp -d /private/tmp/nfcstorage-jcardsim.XXXXXX)"
trap 'rm -rf "$TASK_TEST_BUILD"' EXIT
"$TASK_JAVA_HOME/bin/javac" -cp .tools/jcardsim.jar:.tools/bcprov.jar -d "$TASK_TEST_BUILD" Applet/src/storage/*.java Applet/tests/StorageAppletTest.java
"$TASK_JAVA_HOME/bin/java" -cp "$TASK_TEST_BUILD":.tools/jcardsim.jar:.tools/bcprov.jar StorageAppletTest
