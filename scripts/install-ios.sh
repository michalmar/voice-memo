#!/bin/bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DERIVED_DATA="$HOME/Library/Developer/Xcode/DerivedData/VoicePromptIOS"
BUILT_APP="$DERIVED_DATA/Build/Products/Debug-iphoneos/VoicePromptIOS.app"

find_development_team() {
    local teams
    teams="$(
        python3 <<'PY'
import plistlib
import subprocess

result = subprocess.run(
    ["defaults", "export", "com.apple.dt.Xcode", "-"],
    capture_output=True,
    check=False,
)
if result.returncode != 0:
    raise SystemExit(0)

settings = plistlib.loads(result.stdout)
teams_by_account = settings.get("IDEProvisioningTeamByIdentifier", {})
team_ids = {
    team.get("teamID")
    for account_teams in teams_by_account.values()
    for team in account_teams
    if team.get("isFreeProvisioningTeam") and team.get("teamID")
}
print("\n".join(sorted(team_ids)))
PY
    )"

    if [[ -z "$teams" ]]; then
        echo "Error: Xcode has no signed-in Personal Team." >&2
        echo "Add your Apple Account in Xcode > Settings > Accounts, then try again." >&2
        exit 1
    fi

    if [[ "$(printf '%s\n' "$teams" | wc -l | tr -d ' ')" -ne 1 ]]; then
        echo "Error: multiple Xcode Personal Teams were found:" >&2
        while IFS= read -r team; do
            printf '  %s\n' "$team" >&2
        done <<<"$teams"
        echo "Run with VOICEPROMPT_DEVELOPMENT_TEAM=<team-id> to select one." >&2
        exit 1
    fi

    printf '%s' "$teams"
}

find_wired_iphone() {
    local temp_dir devices_json device_id
    temp_dir="$(mktemp -d)"
    devices_json="$temp_dir/devices.json"

    xcrun devicectl list devices --json-output "$devices_json" >/dev/null

    if ! device_id="$(python3 - "$devices_json" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    devices = json.load(handle).get("result", {}).get("devices", [])

iphones = []
for device in devices:
    hardware = device.get("hardwareProperties", {})
    connection = device.get("connectionProperties", {})
    properties = device.get("deviceProperties", {})
    platform = str(hardware.get("platform", "")).lower()
    model = str(hardware.get("marketingName") or hardware.get("deviceType") or "")
    transport = str(connection.get("transportType", "")).lower()
    pairing = str(connection.get("pairingState", "")).lower()
    identifier = hardware.get("udid") or device.get("identifier")

    if (
        platform == "ios"
        and model.lower().startswith("iphone")
        and transport in {"usb", "wired"}
        and pairing == "paired"
        and identifier
    ):
        iphones.append((str(properties.get("name") or model), str(identifier)))

if not iphones:
    sys.exit(
        "Error: no paired iPhone was found over USB. Connect and unlock it, "
        "trust this Mac, and enable Developer Mode."
    )

if len(iphones) > 1:
    details = "\n".join(f"  {name}: {identifier}" for name, identifier in iphones)
    sys.exit(
        "Error: multiple wired iPhones were found:\n"
        f"{details}\n"
        "Run with VOICEPROMPT_DEVICE_ID=<device-id> to select one."
    )

print(iphones[0][1], end="")
PY
    )"; then
        rm -f "$devices_json"
        rmdir "$temp_dir" 2>/dev/null || true
        return 1
    fi

    rm -f "$devices_json"
    rmdir "$temp_dir" 2>/dev/null || true
    printf '%s' "$device_id"
}

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "Error: this script requires macOS and a full Xcode installation." >&2
    exit 1
fi

for command in xcodebuild xcodegen xcrun python3; do
    if ! command -v "$command" >/dev/null; then
        echo "Error: required command '$command' was not found." >&2
        exit 1
    fi
done

cd "$REPO_ROOT"

if [[ ! -f Apple/Configuration.xcconfig ]]; then
    echo "Error: configure Apple/Configuration.xcconfig before installing." >&2
    echo "See docs/configuration.md." >&2
    exit 1
fi

DEVELOPMENT_TEAM="${VOICEPROMPT_DEVELOPMENT_TEAM:-$(find_development_team)}"
DEVICE_ID="${VOICEPROMPT_DEVICE_ID:-$(find_wired_iphone)}"

echo "Generating the Xcode project..."
make apple-project

echo "Building VoicePromptIOS for device $DEVICE_ID with team $DEVELOPMENT_TEAM..."
xcodebuild -quiet \
    -project Apple/VoicePrompt.xcodeproj \
    -scheme VoicePromptIOS \
    -configuration Debug \
    -destination "id=$DEVICE_ID" \
    -derivedDataPath "$DERIVED_DATA" \
    -allowProvisioningUpdates \
    -allowProvisioningDeviceRegistration \
    CODE_SIGN_STYLE=Automatic \
    "DEVELOPMENT_TEAM=$DEVELOPMENT_TEAM" \
    build

if [[ ! -d "$BUILT_APP" ]]; then
    echo "Error: the iOS build did not produce $BUILT_APP." >&2
    exit 1
fi

echo "Installing VoicePromptIOS on the connected iPhone..."
xcrun devicectl device install app --device "$DEVICE_ID" "$BUILT_APP"

echo "VoicePromptIOS is installed. Open it on the iPhone."
echo "Free Personal Team provisioning expires after seven days; rerun this script to renew it."
