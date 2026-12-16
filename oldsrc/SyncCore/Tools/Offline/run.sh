#!/usr/bin/env bash
# runmacos --source . --command 'bash SyncCore/Tools/Offline/run.sh'
set -euo pipefail
cd "$(dirname "$0")/../../.."
umask 077
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
work=$(cd "$work" && pwd -P)
arch=$(uname -m)
flags=(-swift-version 5 -parse-as-library -O -whole-module-optimization)
files=(SyncCore/Tools/Offline/*.swift PromptDock/Models/*.swift PromptDock/Shared/PromptTemplate.swift
    PromptDock/Services/{AppLanguage,DataSafety,PortableBackup,BackupService}.swift "$work"/{Validation,Support}.swift)

# Keep validation and the real JSON decoder but omit the exporter and keychain-backed reader.
sed '/^extension UTType {/,$d' PromptDock/Services/BackupArchive.swift > "$work/Validation.swift"
cat > "$work/Support.swift" <<'SWIFT'
import Foundation
import SwiftData
// Only the injected safety-copy closure may write; the app's discard ignores non-app URLs.
enum LocalSafetyCopy {
    static func write(_ backup: PromptDockBackup) throws -> URL { fatalError("missing isolated writer") }
    static func discard(_ url: URL) {}
}
#if os(macOS)
enum WidgetSharedStore {
    static var appGroupIdentifier: String { fatalError("unexpected application group") }
}
#endif
SWIFT
sed -n '/^@Model final class ProbeJournal {$/,/^}$/p' Mobile/CloudPromptOutbox.swift >> "$work/Support.swift"

# Inject the audit at the real entry, not the wrapper. Fail closed if the source shape changes.
extract() {
    local side=$1
    python3 - "$side" > "$work/ActualStore.swift" <<'PY'
from pathlib import Path
import re, sys
if sys.argv[1] == 'mac':
    source = Path('PromptDock/Services/DataService.swift').read_text()
    method = 'makeModelContainer'
    config = r'"PromptDockTrial",\s*schema: schema,\s*url: storeURL,\s*cloudKitDatabase: \.none'
    call = 'DataService.makeModelContainer(libraryLocation: .privateTrial(applicationSupport: folder.deletingLastPathComponent()))'
else:
    app = Path('Mobile/PromptDockMobileApp.swift').read_text()
    source = 'import Foundation\nimport SwiftData\n' + re.search(r'^enum MobileLibraryStore \{.*?^\}', app, re.M | re.S)[0]
    method = 'open'
    config = r'"PromptDock", schema: schema, url: storeURL, cloudKitDatabase: \.none'
    call = 'MobileLibraryStore.open(storeURL: url)'
if not re.search(r'ModelConfiguration\(\s*' + config + r'\s*\)', source):
    sys.exit('Missing explicit offline configuration')
signature = r'static func ' + method + r'\([^{}]*\) throws -> ModelContainer \{'
source, count = re.subn(signature, r'\g<0>\n        Audit.hit("actual.open")', source)
if count != 1:
    sys.exit('Cannot instrument actual store entry')
print(source)
print('''
@MainActor func openActualStore(_ url: URL) throws -> ModelContainer {
    let folder = url.deletingLastPathComponent()
    guard url.isFileURL, url.lastPathComponent == "default.store",
          folder.lastPathComponent == "PromptDock Trial" else { throw CocoaError(.fileReadNoPermission) }
    return try ''' + call + '\n}')
PY
}

run_side() {
    local side=$1 scratch="$work/$1-data" udid
    local -a launch
    extract "$side"
    mkdir "$scratch"
    if [[ $side == mac ]]; then
        xcrun --sdk macosx swiftc "${flags[@]}" -target "$arch-apple-macosx14.0" \
            -module-name PromptDock -D PROMPTDOCK_CLOUD_DIRECT "${files[@]}" "$work/ActualStore.swift" \
            PromptDock/Services/CategoryImageProcessor.swift -o "$work/mac"
        launch=("$work/mac")
    else
        sed -n '/^import /p; /^enum CategoryImageProcessor {$/,/^}$/p' Mobile/Organization.swift > "$work/CategoryImageProcessor.swift"
        xcrun --sdk iphonesimulator swiftc "${flags[@]}" -target "$arch-apple-ios17.0-simulator" \
            -module-name PromptDockMobile "${files[@]}" "$work/ActualStore.swift" "$work/CategoryImageProcessor.swift" -o "$work/phone"
        udid=$(xcrun simctl list devices available -j | python3 -c '
import json, sys
phones = [(d["state"] == "Booted", runtime, d["udid"])
          for runtime, devices in json.load(sys.stdin)["devices"].items() if ".iOS-" in runtime
          for d in devices if d["name"].startswith("iPhone")]
if not phones: sys.exit("An available iPhone simulator is required")
print(max(phones)[2])')
        xcrun simctl bootstatus "$udid" -b
        launch=(xcrun simctl spawn "$udid" "$work/phone")
    fi
    "${launch[@]}" "$scratch" seed
    "${launch[@]}" "$scratch" verify
}
case ${1:-both} in
    mac|phone) run_side "$1" ;;
    both) run_side mac; run_side phone ;;
    *) echo 'Usage: run.sh [mac|phone|both]' >&2; exit 2 ;;
esac
