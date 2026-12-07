#!/usr/bin/env bash
set -euo pipefail

team_id="2D8ALY3LCL"
bundle_id="com.typewhisper.mac"
helper_bundle_id="com.typewhisper.typewhisper-mac"
widget_bundle_id="com.typewhisper.mac.widgets"
action_bundle_id="com.typewhisper.mac.transcribe-action"
safari_bundle_id="com.typewhisper.mac.safari-extension"
app_group="$team_id.com.typewhisper.mac"
icloud_container="iCloud.com.typewhisper.sync"
# API key sync: shared with TypeWhisper for iOS, used only by the iCloud helper.
keychain_access_group="$team_id.com.typewhisper.writing-services"
require_notarization=false
spawn_test=false
app_path=""

usage() {
  echo "Usage: $0 [--require-notarization] [--spawn] <TypeWhisper.app> | --self-test" >&2
}

contains_unresolved_variable() {
  # shellcheck disable=SC2016 # The build-setting marker must remain literal.
  grep -F '$(' >/dev/null
}

plist_array_contains() {
  local plist_path="$1"
  local key_path="$2"
  local expected_value="$3"
  local index=0
  local value

  while value="$(
    /usr/libexec/PlistBuddy -c "Print :$key_path:$index" "$plist_path" 2>/dev/null
  )"; do
    if [[ "$value" == "$expected_value" ]]; then
      return 0
    fi
    index=$((index + 1))
  done
  return 1
}

plist_array_contains_or_wildcard() {
  local plist_path="$1"
  local key_path="$2"
  local expected_value="$3"
  local scalar_value

  scalar_value="$(/usr/libexec/PlistBuddy -c "Print :$key_path" "$plist_path" 2>/dev/null || true)"
  [[ "$scalar_value" == "*" ]] ||
    plist_array_contains "$plist_path" "$key_path" "$expected_value" ||
    plist_array_contains "$plist_path" "$key_path" '*'
}

plist_array_equals_single_value() {
  local plist_path="$1"
  local key_path="$2"
  local expected_value="$3"
  local first_value

  first_value="$(
    /usr/libexec/PlistBuddy -c "Print :$key_path:0" "$plist_path" 2>/dev/null
  )" || return 1
  [[ "$first_value" == "$expected_value" ]] || return 1
  ! /usr/libexec/PlistBuddy -c "Print :$key_path:1" "$plist_path" >/dev/null 2>&1
}

widget_has_forbidden_entitlement() {
  grep -Eq \
    'com\.apple\.developer\.(applesignin|icloud|ubiquity)|com\.apple\.security\.(automation|cs\.disable-library-validation|device\.audio-input|network)' \
    >/dev/null
}

main_has_icloud_entitlement() {
  grep -Eq 'com\.apple\.developer\.(icloud|ubiquity)' >/dev/null
}

helper_has_forbidden_entitlement() {
  grep -Eq \
    'com\.apple\.developer\.applesignin|com\.apple\.security\.(accessibility|automation|cs\.disable-library-validation|device\.|personal-information|network\.(server|client))' \
    >/dev/null
}

plist_boolean_is_true() {
  local plist_path="$1"
  local key_path="$2"
  [[ "$(/usr/libexec/PlistBuddy -c "Print :$key_path" "$plist_path" 2>/dev/null)" == "true" ]]
}

contains_hardened_runtime_flag() {
  grep -Eq 'flags=0x[0-9a-fA-F]+\(.*runtime.*\)'
}

asset_catalog_contains_name() {
  local expected_name="$1"
  grep -E "\"Name\"[[:space:]]*:[[:space:]]*\"${expected_name}\"" >/dev/null
}

self_test() {
  (
    wildcard_plist="$(mktemp "${TMPDIR:-/tmp}/typewhisper-wildcard-test.XXXXXX")"
    trap 'rm -f "$wildcard_plist"' EXIT
    plutil -create xml1 "$wildcard_plist"
    /usr/libexec/PlistBuddy -c 'Add :services array' "$wildcard_plist"
    /usr/libexec/PlistBuddy -c 'Add :services:0 string *' "$wildcard_plist"
    if ! plist_array_contains_or_wildcard "$wildcard_plist" services CloudDocuments; then
      echo "self-test failed: array wildcard was not accepted" >&2
      exit 1
    fi
  ) || return 1

  # shellcheck disable=SC2016 # Exercise the literal unresolved marker.
  if printf '%s\n' '<string>$(ICLOUD_CONTAINER_ID)</string>' | contains_unresolved_variable; then
    :
  else
    echo "self-test failed: unresolved build setting was not detected" >&2
    return 1
  fi
  if printf '%s\n' '<string>iCloud.com.typewhisper.sync</string>' | contains_unresolved_variable; then
    echo "self-test failed: resolved value was rejected" >&2
    return 1
  fi
  if ! printf '%s\n' '<key>com.apple.developer.icloud-services</key>' | widget_has_forbidden_entitlement; then
    echo "self-test failed: forbidden widget entitlement was not detected" >&2
    return 1
  fi
  if printf '%s\n' '<key>com.apple.security.application-groups</key>' | widget_has_forbidden_entitlement; then
    echo "self-test failed: allowed widget entitlement was rejected" >&2
    return 1
  fi
  if ! printf '%s\n' '<key>com.apple.developer.icloud-services</key>' | main_has_icloud_entitlement; then
    echo "self-test failed: main-app iCloud entitlement was not detected" >&2
    return 1
  fi
  if printf '%s\n' '<key>com.apple.security.application-groups</key>' | main_has_icloud_entitlement; then
    echo "self-test failed: non-iCloud main entitlement was rejected" >&2
    return 1
  fi
  if ! printf '%s\n' '<key>com.apple.security.device.audio-input</key>' | helper_has_forbidden_entitlement; then
    echo "self-test failed: microphone access in helper was not detected" >&2
    return 1
  fi
  if printf '%s\n' '<key>com.apple.security.application-groups</key>' | helper_has_forbidden_entitlement; then
    echo "self-test failed: allowed helper app group was rejected" >&2
    return 1
  fi
  if ! printf '%s\n' 'CodeDirectory flags=0x10000(runtime)' | contains_hardened_runtime_flag; then
    echo "self-test failed: hardened runtime flag was not detected" >&2
    return 1
  fi
  if printf '%s\n' 'CodeDirectory flags=0x0(none)' | contains_hardened_runtime_flag; then
    echo "self-test failed: missing hardened runtime was accepted" >&2
    return 1
  fi
  if ! printf '%s\n' '{"Name":"FinderActionIcon"}' | asset_catalog_contains_name FinderActionIcon; then
    echo "self-test failed: compiled asset name was not detected" >&2
    return 1
  fi
  if printf '%s\n' '{"Name":"OtherIcon"}' | asset_catalog_contains_name FinderActionIcon; then
    echo "self-test failed: missing compiled asset name was accepted" >&2
    return 1
  fi
  echo "release signing self-test passed"
}

if [[ $# -eq 1 && "$1" == "--self-test" ]]; then
  self_test
  exit 0
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --require-notarization) require_notarization=true; shift ;;
    --spawn) spawn_test=true; shift ;;
    -h|--help) usage; exit 0 ;;
    -*) echo "error: unknown option: $1" >&2; usage; exit 2 ;;
    *)
      if [[ -n "$app_path" ]]; then
        echo "error: multiple app paths provided" >&2
        usage
        exit 2
      fi
      app_path="$1"
      shift
      ;;
  esac
done

if [[ -z "$app_path" || ! -d "$app_path" ]]; then
  usage
  exit 2
fi

widget_path="$app_path/Contents/PlugIns/TypeWhisperWidgetExtension.appex"
action_path="$app_path/Contents/PlugIns/TypeWhisperTranscribeAction.appex"
safari_path="$app_path/Contents/PlugIns/TypeWhisperSafariExtension.appex"
helper_path="$app_path/Contents/XPCServices/TypeWhisperICloudBridge.xpc"
main_profile_path="$app_path/Contents/embedded.provisionprofile"
helper_profile_path="$helper_path/Contents/embedded.provisionprofile"
info_plist="$app_path/Contents/Info.plist"
if [[ ! -d "$widget_path" ]]; then
  echo "error: widget extension is missing" >&2
  exit 1
fi
if [[ ! -d "$action_path" ]]; then
  echo "error: Finder transcription action is missing" >&2
  exit 1
fi
if [[ ! -f "$safari_path/Contents/Resources/manifest.json" ]]; then
  echo "error: Safari web extension or its manifest is missing" >&2
  exit 1
fi
if [[ ! -d "$helper_path" ]]; then
  echo "error: iCloud bridge XPC service is missing" >&2
  exit 1
fi

temporary_dir="$(mktemp -d "${TMPDIR:-/tmp}/typewhisper-signing-check.XXXXXX")"
cleanup() {
  rm -rf "$temporary_dir"
}
trap cleanup EXIT

decoded_profile="$temporary_dir/profile.plist"
main_entitlements="$temporary_dir/main-entitlements.plist"
widget_entitlements="$temporary_dir/widget-entitlements.plist"
action_entitlements="$temporary_dir/action-entitlements.plist"
safari_entitlements="$temporary_dir/safari-entitlements.plist"
helper_entitlements="$temporary_dir/helper-entitlements.plist"
codesign -d --entitlements :- "$app_path" > "$main_entitlements" 2>/dev/null
codesign -d --entitlements :- "$widget_path" > "$widget_entitlements" 2>/dev/null
codesign -d --entitlements :- "$action_path" > "$action_entitlements" 2>/dev/null
codesign -d --entitlements :- "$safari_path" > "$safari_entitlements" 2>/dev/null
codesign -d --entitlements :- "$helper_path" > "$helper_entitlements" 2>/dev/null

actual_bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$info_plist")"
icloud_enabled="$(/usr/libexec/PlistBuddy -c 'Print :TypeWhisperICloudEnabled' "$info_plist")"

[[ "$actual_bundle_id" == "$bundle_id" ]] || {
  echo "error: main bundle identifier is '$actual_bundle_id'" >&2
  exit 1
}
[[ ! -f "$main_profile_path" ]] || {
  echo "error: main app unexpectedly contains a provisioning profile; iCloud must remain isolated in the helper" >&2
  exit 1
}
if plutil -convert xml1 -o - "$main_entitlements" | main_has_icloud_entitlement; then
  echo "error: main app contains iCloud entitlements; its existing TCC identity must stay unchanged" >&2
  exit 1
fi
if /usr/libexec/PlistBuddy -c 'Print :keychain-access-groups' "$main_entitlements" >/dev/null 2>&1; then
  echo "error: main app contains keychain access groups; only the iCloud helper may use them" >&2
  exit 1
fi
[[ -f "$helper_profile_path" ]] || {
  echo "error: Developer ID provisioning profile is missing from the iCloud helper" >&2
  exit 1
}
security cms -D -i "$helper_profile_path" > "$decoded_profile"
profile_team="$(/usr/libexec/PlistBuddy -c 'Print :TeamIdentifier:0' "$decoded_profile")"
profile_app_id="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.application-identifier' "$decoded_profile")"
profile_icloud_environment="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.developer.icloud-container-environment' "$decoded_profile" 2>/dev/null || true)"
profile_expiration="$(plutil -extract ExpirationDate raw -o - "$decoded_profile")"
profile_all_devices="$(/usr/libexec/PlistBuddy -c 'Print :ProvisionsAllDevices' "$decoded_profile" 2>/dev/null || true)"

[[ "$icloud_enabled" == "YES" ]] || {
  echo "error: iCloud release does not declare iCloud enabled" >&2
  exit 1
}
[[ "$profile_team" == "$team_id" ]] || {
  echo "error: profile team is '$profile_team'" >&2
  exit 1
}
[[ "$profile_app_id" == "$team_id.$helper_bundle_id" ]] || {
  echo "error: profile application identifier is '$profile_app_id'" >&2
  exit 1
}
[[ "$profile_all_devices" == "true" ]] || {
  echo "error: embedded profile is not a Developer ID profile" >&2
  exit 1
}
[[ "$profile_icloud_environment" == "Production" ]] || {
  echo "error: embedded profile iCloud environment is '$profile_icloud_environment'" >&2
  exit 1
}
plist_array_contains \
  "$decoded_profile" \
  "Entitlements:com.apple.developer.icloud-container-identifiers" \
  "$icloud_container" || {
  echo "error: profile is missing iCloud container '$icloud_container'" >&2
  exit 1
}
plist_array_contains \
  "$decoded_profile" \
  "Entitlements:com.apple.developer.ubiquity-container-identifiers" \
  "$icloud_container" || {
  echo "error: profile is missing ubiquity container '$icloud_container'" >&2
  exit 1
}
plist_array_contains_or_wildcard \
  "$decoded_profile" \
  "Entitlements:com.apple.developer.icloud-services" \
  "CloudDocuments" || {
  echo "error: profile does not enable CloudDocuments" >&2
  exit 1
}
plist_array_contains \
  "$decoded_profile" \
  "Entitlements:keychain-access-groups" \
  "$keychain_access_group" ||
  plist_array_contains \
    "$decoded_profile" \
    "Entitlements:keychain-access-groups" \
    "$team_id.*" || {
  echo "error: profile does not allow keychain access group '$keychain_access_group'" >&2
  exit 1
}
expiration_epoch="$(date -j -f '%Y-%m-%dT%H:%M:%SZ' "$profile_expiration" '+%s')"
(( expiration_epoch > $(date '+%s') )) || {
  echo "error: profile expired at $profile_expiration" >&2
  exit 1
}

helper_application_id="$(/usr/libexec/PlistBuddy -c 'Print :com.apple.application-identifier' "$helper_entitlements")"
helper_team="$(/usr/libexec/PlistBuddy -c 'Print :com.apple.developer.team-identifier' "$helper_entitlements")"
helper_icloud_environment="$(/usr/libexec/PlistBuddy -c 'Print :com.apple.developer.icloud-container-environment' "$helper_entitlements")"

[[ "$helper_application_id" == "$team_id.$helper_bundle_id" ]] || {
  echo "error: signed helper application identifier is '$helper_application_id'" >&2
  exit 1
}
[[ "$helper_team" == "$team_id" ]] || {
  echo "error: signed helper team identifier is '$helper_team'" >&2
  exit 1
}
[[ "$helper_icloud_environment" == "Production" ]] || {
  echo "error: signed helper iCloud environment is '$helper_icloud_environment'" >&2
  exit 1
}

plist_array_equals_single_value \
  "$main_entitlements" \
  "com.apple.security.application-groups" \
  "$app_group" || {
  echo "error: signed app group is incorrect" >&2
  exit 1
}
for required_main_entitlement in \
  com.apple.security.automation.apple-events \
  com.apple.security.cs.disable-library-validation \
  com.apple.security.device.audio-input \
  com.apple.security.network.client \
  com.apple.security.personal-information.addressbook \
  com.apple.security.personal-information.calendars; do
  if ! plist_boolean_is_true "$main_entitlements" "$required_main_entitlement"; then
    echo "error: main app lost required entitlement '$required_main_entitlement'; existing permissions must be preserved" >&2
    exit 1
  fi
done

helper_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$helper_path/Contents/Info.plist")"
[[ "$helper_id" == "$helper_bundle_id" ]] || {
  echo "error: iCloud helper bundle identifier is '$helper_id'" >&2
  exit 1
}
plist_array_equals_single_value \
  "$helper_entitlements" \
  "com.apple.security.application-groups" \
  "$app_group" || {
  echo "error: signed helper app group is incorrect" >&2
  exit 1
}
if plutil -convert xml1 -o - "$helper_entitlements" | helper_has_forbidden_entitlement; then
  echo "error: iCloud helper contains TCC-sensitive or unrelated entitlements" >&2
  exit 1
fi
if ! plist_array_equals_single_value \
    "$helper_entitlements" \
    "com.apple.developer.icloud-container-identifiers" \
    "$icloud_container" ||
  ! plist_array_equals_single_value \
    "$helper_entitlements" \
    "com.apple.developer.ubiquity-container-identifiers" \
    "$icloud_container" ||
  ! plist_array_equals_single_value \
    "$helper_entitlements" \
    "com.apple.developer.icloud-services" \
    "CloudDocuments"; then
  echo "error: signed helper iCloud containers are incorrect" >&2
  exit 1
fi
plist_array_equals_single_value \
  "$helper_entitlements" \
  "keychain-access-groups" \
  "$keychain_access_group" || {
  echo "error: signed helper keychain access group is incorrect (API key sync)" >&2
  exit 1
}
if /usr/libexec/PlistBuddy -c 'Print :com.apple.developer.applesignin' "$main_entitlements" >/dev/null 2>&1; then
  echo "error: native Sign in with Apple entitlement must not be signed into the Developer ID app" >&2
  exit 1
fi

widget_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$widget_path/Contents/Info.plist")"
widget_sandbox="$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.app-sandbox' "$widget_entitlements")"
[[ "$widget_id" == "$widget_bundle_id" ]] || {
  echo "error: widget bundle identifier is '$widget_id'" >&2
  exit 1
}
if [[ "$widget_sandbox" != "true" ]] ||
  ! plist_array_equals_single_value \
    "$widget_entitlements" \
    "com.apple.security.application-groups" \
    "$app_group"; then
  echo "error: widget sandbox or app group entitlement is incorrect" >&2
  exit 1
fi
if plutil -convert xml1 -o - "$widget_entitlements" | widget_has_forbidden_entitlement; then
  echo "error: widget contains main-app-only entitlements" >&2
  exit 1
fi

action_info_plist="$action_path/Contents/Info.plist"
action_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$action_info_plist")"
action_extension_point="$(/usr/libexec/PlistBuddy -c 'Print :NSExtension:NSExtensionPointIdentifier' "$action_info_plist")"
action_finder_icon="$(/usr/libexec/PlistBuddy -c 'Print :NSExtension:NSExtensionAttributes:NSExtensionServiceFinderPreviewIconName' "$action_info_plist")"
action_assets="$action_path/Contents/Resources/Assets.car"
action_sandbox="$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.app-sandbox' "$action_entitlements")"
action_read_only="$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.files.user-selected.read-only' "$action_entitlements")"
[[ "$action_id" == "$action_bundle_id" ]] || {
  echo "error: Finder transcription action bundle identifier is '$action_id'" >&2
  exit 1
}
[[ "$action_extension_point" == "com.apple.services" ]] || {
  echo "error: Finder transcription action extension point is '$action_extension_point'" >&2
  exit 1
}
if [[ "$action_finder_icon" != "FinderActionIcon" || ! -f "$action_assets" ]] ||
  ! xcrun assetutil --info "$action_assets" 2>/dev/null |
    asset_catalog_contains_name "$action_finder_icon"; then
  echo "error: Finder transcription action icon is missing or incorrectly configured" >&2
  exit 1
fi
for locale in de ja zh-Hans; do
  localized_action_info="$action_path/Contents/Resources/$locale.lproj/InfoPlist.strings"
  if [[ ! -f "$localized_action_info" ]] ||
    ! /usr/libexec/PlistBuddy \
      -c 'Print :NSExtensionServiceFinderPreviewLabel' \
      "$localized_action_info" >/dev/null 2>&1; then
    echo "error: Finder transcription action localization is missing for '$locale'" >&2
    exit 1
  fi
done
if [[ "$action_sandbox" != "true" || "$action_read_only" != "true" ]] ||
  ! plist_boolean_is_true \
    "$action_info_plist" \
    "NSExtension:NSExtensionAttributes:NSExtensionServiceAllowsFinderPreviewItem"; then
  echo "error: Finder transcription action sandbox, file access, or Finder visibility is incorrect" >&2
  exit 1
fi
if plutil -convert xml1 -o - "$action_entitlements" | widget_has_forbidden_entitlement; then
  echo "error: Finder transcription action contains main-app-only entitlements" >&2
  exit 1
fi

safari_info_plist="$safari_path/Contents/Info.plist"
safari_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$safari_info_plist")"
safari_extension_point="$(/usr/libexec/PlistBuddy -c 'Print :NSExtension:NSExtensionPointIdentifier' "$safari_info_plist")"
safari_group_key="$(/usr/libexec/PlistBuddy -c 'Print :AppGroupIdentifier' "$safari_info_plist")"
safari_sandbox="$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.app-sandbox' "$safari_entitlements")"
# The handler finds its app's connection file by removing this suffix from its identifier.
[[ "$safari_id" == "$safari_bundle_id" && "$safari_id" == "$bundle_id.safari-extension" ]] || {
  echo "error: Safari web extension bundle identifier is '$safari_id'" >&2
  exit 1
}
[[ "$safari_extension_point" == "com.apple.Safari.web-extension" ]] || {
  echo "error: Safari web extension point is '$safari_extension_point'" >&2
  exit 1
}
if [[ "$safari_sandbox" != "true" || "$safari_group_key" != "$app_group" ]] ||
  ! plist_array_equals_single_value \
    "$safari_entitlements" \
    "com.apple.security.application-groups" \
    "$app_group"; then
  echo "error: Safari web extension sandbox or app group is incorrect" >&2
  exit 1
fi
if plutil -convert xml1 -o - "$safari_entitlements" | widget_has_forbidden_entitlement; then
  echo "error: Safari web extension contains main-app-only entitlements" >&2
  exit 1
fi

plists_to_check=("$info_plist" "$main_entitlements" "$widget_entitlements" "$action_info_plist" "$action_entitlements" "$safari_info_plist" "$safari_entitlements" "$helper_entitlements")
if [[ -f "$decoded_profile" ]]; then
  plists_to_check+=("$decoded_profile")
fi
for plist in "${plists_to_check[@]}"; do
  if plutil -convert xml1 -o - "$plist" | contains_unresolved_variable; then
    echo "error: unresolved build setting found in $(basename "$plist")" >&2
    exit 1
  fi
done

codesign --verify --deep --strict --verbose=2 "$app_path"
signature_details="$(codesign -dvvv "$app_path" 2>&1)"
widget_signature_details="$(codesign -dvvv "$widget_path" 2>&1)"
action_signature_details="$(codesign -dvvv "$action_path" 2>&1)"
helper_signature_details="$(codesign -dvvv "$helper_path" 2>&1)"
main_designated_requirement="$(codesign -dr - "$app_path" 2>&1)"
grep -Fq "Authority=Developer ID Application:" <<< "$signature_details" || {
  echo "error: app is not signed with Developer ID Application" >&2
  exit 1
}
grep -Fq "TeamIdentifier=$team_id" <<< "$signature_details" || {
  echo "error: signature team identifier does not match" >&2
  exit 1
}
grep -Fq "identifier \"$bundle_id\"" <<< "$main_designated_requirement" || {
  echo "error: main app designated requirement does not preserve bundle identifier '$bundle_id'" >&2
  exit 1
}
grep -Fq "$team_id" <<< "$main_designated_requirement" || {
  echo "error: main app designated requirement does not preserve team '$team_id'" >&2
  exit 1
}
grep -Fq "Authority=Developer ID Application:" <<< "$helper_signature_details" || {
  echo "error: iCloud helper is not signed with Developer ID Application" >&2
  exit 1
}
grep -Fq "TeamIdentifier=$team_id" <<< "$helper_signature_details" || {
  echo "error: helper signature team identifier does not match" >&2
  exit 1
}
contains_hardened_runtime_flag <<< "$signature_details" || {
  echo "error: main app does not have the hardened runtime enabled" >&2
  exit 1
}
contains_hardened_runtime_flag <<< "$widget_signature_details" || {
  echo "error: widget does not have the hardened runtime enabled" >&2
  exit 1
}
contains_hardened_runtime_flag <<< "$action_signature_details" || {
  echo "error: Finder transcription action does not have the hardened runtime enabled" >&2
  exit 1
}
contains_hardened_runtime_flag <<< "$helper_signature_details" || {
  echo "error: iCloud helper does not have the hardened runtime enabled" >&2
  exit 1
}

if [[ "$require_notarization" == true ]]; then
  spctl --assess --type execute --verbose=2 "$app_path"
  xcrun stapler validate "$app_path"
fi

if [[ "$spawn_test" == true ]]; then
  executable="$app_path/Contents/MacOS/TypeWhisper"
  spawn_log="$temporary_dir/spawn.log"
  "$executable" > "$spawn_log" 2>&1 &
  spawned_pid=$!
  sleep 3
  if ! kill -0 "$spawned_pid" 2>/dev/null; then
    echo "error: app did not remain alive after spawn" >&2
    cat "$spawn_log" >&2
    exit 1
  fi
  kill "$spawned_pid"
  wait "$spawned_pid" 2>/dev/null || true
fi

echo "release signing check passed: $app_path"
