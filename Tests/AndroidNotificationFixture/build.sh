#!/bin/sh
set -eu

fixture=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
output="$fixture/../../.build/notification-acceptance"
sdk="${ANDROID_HOME:?Set ANDROID_HOME to the Android SDK}"
platform="$sdk/platforms/${PHONELINK_ANDROID_PLATFORM:-android-37.0}/android.jar"
tools="$sdk/build-tools/${PHONELINK_ANDROID_BUILD_TOOLS:-37.0.0}"

mkdir -p "$output/classes"
cd "$output"
javac --release 8 -classpath "$platform" -d classes "$fixture/FixtureActivity.java" "$fixture/ReplyReceiver.java"
"$tools/d8" --lib "$platform" --output . classes/dev/seokjong/phonelink/acceptance/*.class
"$tools/aapt2" link -I "$platform" --manifest "$fixture/AndroidManifest.xml" -o unsigned.apk
zip -q unsigned.apk classes.dex
"$tools/zipalign" -f 4 unsigned.apk aligned.apk
if [ ! -f fixture.jks ]; then
    keytool -genkeypair -keystore fixture.jks -storepass android -keypass android -alias fixture \
        -dname 'CN=PhoneLinkMac Local Acceptance' -keyalg RSA -keysize 2048 -validity 365
fi
"$tools/apksigner" sign --ks fixture.jks --ks-pass pass:android --out fixture.apk aligned.apk
"$tools/apksigner" verify fixture.apk
