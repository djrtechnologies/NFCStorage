#!/bin/bash
# Java 8 and Java Card 3.0.5 SDK; run before building the iOS app.
# Override TASK_JAVA_HOME and JAVACARD_SDK for your installations.
set -euo pipefail
cd "$(dirname "$0")/.."
TASK_JAVA_HOME="${TASK_JAVA_HOME:-$PWD/.tools/jdk8u514-b01/Contents/Home}"
SDK="${JAVACARD_SDK:-$PWD/.tools/javacard}"
TASK_APPLET_BUILD="$(mktemp -d /private/tmp/nfcstorage-applet.XXXXXX)"
trap 'rm -rf "$TASK_APPLET_BUILD"' EXIT
mkdir -p "$TASK_APPLET_BUILD/classes" "$TASK_APPLET_BUILD/converted" "$TASK_APPLET_BUILD/ext" App/Resources
"$TASK_JAVA_HOME/bin/javac" -extdirs "$TASK_APPLET_BUILD/ext" -source 7 -target 7 -g -bootclasspath "$SDK/lib/api_classic.jar" -d "$TASK_APPLET_BUILD/classes" Applet/src/storage/*.java
"$TASK_JAVA_HOME/bin/java" -cp "$SDK/lib/*" com.sun.javacard.converter.Main -classdir "$TASK_APPLET_BUILD/classes" -exportpath "$SDK/api_export_files" -d "$TASK_APPLET_BUILD/converted" -out CAP EXP JCA -applet 0xF0:0x4E:0x46:0x43:0x53:0x54:0x4F:0x52:0x45:0x02:0x01 storage.StorageApplet storage 0xF0:0x4E:0x46:0x43:0x53:0x54:0x4F:0x52:0x45:0x02 2.0
mkdir -p .build/applet
cp "$TASK_APPLET_BUILD/converted"/storage/javacard/storage.jca .build/applet/storage.jca
cp "$TASK_APPLET_BUILD/converted"/storage/javacard/storage.cap App/Resources/NFCStorage.cap
python3 Scripts/prepare-cap.py
shasum -a 256 App/Resources/NFCStorage.cap
