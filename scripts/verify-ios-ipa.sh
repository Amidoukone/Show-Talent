#!/usr/bin/env bash
set -euo pipefail

# Run on the Codemagic macOS builder after flutter build ipa and before upload.
expected_bundle_id="${1:?Expected iOS bundle ID is required}"
expected_aps_environment="${2:-production}"
ipa_path="${3:-}"

if [[ -z "$ipa_path" ]]; then
  shopt -s nullglob
  ipa_files=(build/ios/ipa/*.ipa)
  if [[ ${#ipa_files[@]} -ne 1 ]]; then
    echo "Expected exactly one IPA in build/ios/ipa; found ${#ipa_files[@]}." >&2
    exit 1
  fi
  ipa_path="${ipa_files[0]}"
fi

verify_dir="$(mktemp -d)"
trap 'rm -rf "$verify_dir"' EXIT
unzip -q "$ipa_path" -d "$verify_dir"
app_path="$(find "$verify_dir/Payload" -maxdepth 1 -type d -name '*.app' -print -quit)"
if [[ -z "$app_path" ]]; then
  echo "No app bundle found in IPA." >&2
  exit 1
fi

codesign --verify --strict "$app_path"
codesign -d --entitlements :- "$app_path" > "$verify_dir/entitlements.plist" 2> "$verify_dir/codesign.log"
actual_bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app_path/Info.plist")"
actual_aps_environment="$(/usr/libexec/PlistBuddy -c 'Print :aps-environment' "$verify_dir/entitlements.plist" 2>/dev/null || true)"
associated_domain="$(/usr/libexec/PlistBuddy -c 'Print :com.apple.developer.associated-domains:0' "$verify_dir/entitlements.plist" 2>/dev/null || true)"

if [[ "$actual_bundle_id" != "$expected_bundle_id" ]]; then
  echo "IPA bundle ID mismatch: $actual_bundle_id (expected $expected_bundle_id)." >&2
  exit 1
fi
if [[ "$actual_aps_environment" != "$expected_aps_environment" ]]; then
  echo "Signed APNs entitlement mismatch: ${actual_aps_environment:-missing} (expected $expected_aps_environment)." >&2
  exit 1
fi
expected_domain="applinks:adfoot.org"
if [[ "$expected_bundle_id" == "org.adfoot.app.staging" ]]; then
  expected_domain="applinks:adfoot-staging.firebaseapp.com"
fi
if [[ "$associated_domain" != "$expected_domain" ]]; then
  echo "Signed associated domain mismatch: ${associated_domain:-missing} (expected $expected_domain)." >&2
  exit 1
fi

# The private scheme, which no other check here would notice going missing.
#
# Info.plist declares it as $(ADFOOT_LINK_SCHEME), resolved from the xcconfig
# of the build configuration. When a build variable does not resolve, Xcode
# does not fail: it substitutes an empty string, and the app ships with
# <string></string> as its only registered scheme. Nothing downstream
# complains, the IPA uploads, TestFlight installs it -- and a shared link
# opened from inside WhatsApp or Facebook silently stops reaching the app,
# which is the one case the scheme exists for. The associated domain above
# covers Safari and Chrome; it says nothing about this.
#
# Mirror of ADFOOT_LINK_SCHEME in ios/Flutter/*.xcconfig and of
# manifestPlaceholders.adfootLinkScheme in android/app/build.gradle. One
# scheme per environment, so two builds installed side by side never make the
# OS ask which app should take the link.
case "$expected_bundle_id" in
  org.adfoot.app) expected_scheme="adfoot" ;;
  org.adfoot.app.staging) expected_scheme="adfoot-staging" ;;
  org.adfoot.app.local) expected_scheme="adfoot-local" ;;
  *)
    echo "No expected URL scheme is defined for bundle ID $expected_bundle_id." >&2
    exit 1
    ;;
esac
url_scheme="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleURLTypes:0:CFBundleURLSchemes:0' "$app_path/Info.plist" 2>/dev/null || true)"
if [[ -z "$url_scheme" ]]; then
  echo "No URL scheme registered in Info.plist (expected $expected_scheme)." >&2
  echo "An unresolved \$(ADFOOT_LINK_SCHEME) is substituted as an empty string rather than failing the build." >&2
  exit 1
fi
if [[ "$url_scheme" != "$expected_scheme" ]]; then
  echo "Registered URL scheme mismatch: $url_scheme (expected $expected_scheme)." >&2
  exit 1
fi
if [[ ! -f "$app_path/PrivacyInfo.xcprivacy" ]]; then
  echo "Missing PrivacyInfo.xcprivacy inside app bundle: $app_path" >&2
  exit 1
fi

echo "Verified signed IPA: bundle=$actual_bundle_id, APNs=$actual_aps_environment, domain=$associated_domain, scheme=$url_scheme"
