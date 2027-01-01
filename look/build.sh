set -e
app=$1/Look.app; mkdir -p "$app"
sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
xcrun derq query -f xml -i look/ent.plist -o ent.der --raw
xcrun swiftc -sdk "$sdk" -target arm64-apple-ios27.0-simulator -swift-version 5 -module-name Look look/main.swift -o "$app/Look" \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __entitlements -Xlinker look/ent.plist \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __ents_der -Xlinker ent.der 2>&1 | grep -E "error" || true
cp look/Info.plist "$app/"
codesign -f -s - "$app"
