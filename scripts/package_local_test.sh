#!/bin/zsh
# Build and sign an isolated local app without modifying the release plist.
set -euo pipefail
cd "${0:A:h:h}"
build="$(/usr/bin/plutil -extract CFBundleVersion raw resource/Info.plist)_test"
target="$PWD/dist/$build/CodexQuotaChecker.app"
stage="$(mktemp -d "${TMPDIR:-/tmp}/quota-local.XXXXXXXX")"
trap 'rm -rf -- "$stage"' EXIT
./scripts/package_app.sh --output "$stage"
app="$stage/CodexQuotaChecker.app"
plist="$app/Contents/Info.plist"
/usr/bin/plutil -replace CFBundleVersion -string "$build" "$plist"
/usr/bin/plutil -replace CFBundleIdentifier -string com.jh-shi-n.codexquotamonitor.localtest "$plist"
for key in CFBundleName CFBundleDisplayName; do
    /usr/bin/plutil -replace "$key" -string "LLM Quota Checker $build" "$plist"
done
/usr/bin/codesign --force --deep --sign - --timestamp=none "$app"
/usr/bin/codesign --verify --deep --strict "$app"
mkdir -p "${target:h}"
if [[ -e "$target" ]]; then
    [[ "$(/usr/bin/plutil -extract CFBundleIdentifier raw "$target/Contents/Info.plist")" == com.jh-shi-n.codexquotamonitor.localtest ]]
    mv "$target" "$stage/previous.app"
fi
if ! mv "$app" "$target"; then
    if [[ -d "$stage/previous.app" ]]; then mv "$stage/previous.app" "$target"; fi
    exit 1
fi
print "$target"
