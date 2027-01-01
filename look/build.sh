set -e
app=$1/Look.app; mkdir -p "$app"
sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
xcrun swiftc -sdk "$sdk" -target arm64-apple-ios27.0-simulator -swift-version 5 -module-name Look look/main.swift -o "$app/Look" \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __entitlements -Xlinker look/ent.plist
cp look/Info.plist "$app/"
codesign -f -s - --entitlements look/ent.plist "$app"
