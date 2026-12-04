#!/usr/bin/env bash
# The bundled SDK Core: the copy that ships inside the SDK and runs whenever no downloaded copy can
# (spec section 5). It lives in packages/formbricks/assets/sdk_core as mobile.umd.cjs, next to the
# {version, sha256, commit} it was published with in mobile-build.json. `commit` is the
# formbricks/formbricks commit whose packages/sdk-core/mobile-build.json records the same version and
# sha256, so a reviewer can find the source that built the file.
#
#   tool/sdk_core/update_bundled_sdk_core.sh --commit <40-hex commit> [manifest-url]
#     Reads a server's manifest (Formbricks Cloud's by default), downloads the copy it names for this
#     shell's protocol, checks its SHA-256, checks that the commit records the same version and sha256,
#     and writes the file and its {version, sha256, commit}. Nothing is written unless every check
#     passes. Commit both files together.
#
#   tool/sdk_core/update_bundled_sdk_core.sh --check
#     Fails unless the committed file matches its recorded sha256 and the recorded commit records the
#     same version and sha256. `make script-tests` runs it in CI.
#
# Env: BUNDLED_DIR (default: the SDK's assets/sdk_core folder), PROTOCOL (default 1, this shell's protocol),
#      CURL (default curl; tests swap in a fake server).
# Tests: tool/sdk_core/update_bundled_sdk_core_test.sh
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
bundled_dir="${BUNDLED_DIR:-$here/../../packages/formbricks/assets/sdk_core}"
protocol="${PROTOCOL:-1}"
curl_cmd="${CURL:-curl}"
cloud_manifest="https://app.formbricks.com/js/sdk/mobile.json"

die() {
  echo "error: $*" >&2
  exit 1
}

sha256_of() {
  shasum -a 256 "$1" | cut -d' ' -f1
}

# scheme://host[:port] of a URL, lower-cased.
origin_of() {
  sed -E 's#^([a-zA-Z][a-zA-Z0-9+.-]*://[^/?#]+).*#\1#' <<<"$1" | tr '[:upper:]' '[:lower:]'
}

# $2 resolved against the manifest URL $1, as the SDK's Loader resolves it.
resolve() {
  local base="${1%%[?#]*}" ref="$2"
  case "$ref" in
    *://*) echo "$ref" ;;
    //*) echo "${base%%://*}:$ref" ;;
    /*) echo "$(origin_of "$base")$ref" ;;
    [?#]*) echo "$base$ref" ;;
    *) echo "${base%/*}/$ref" ;;
  esac
}

fetch() {
  "$curl_cmd" --fail --silent --show-error --location --proto '=https' --max-time 60 --output "$2" "$1"
}

# Fails unless formbricks/formbricks at commit $1 records version $2 and sha256 $3 for SDK Core's
# mobile build. $4 is a folder for the download.
check_source() {
  local commit="$1" version="$2" sha256="$3" dir="$4" url recorded
  [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || die "the commit must be 40 lower-case hex characters: ${commit:-none}"
  url="https://raw.githubusercontent.com/formbricks/formbricks/$commit/packages/sdk-core/mobile-build.json"
  fetch "$url" "$dir/source-build.json" || die "could not read $url"
  recorded="$(jq -r '"\(.version) \(.sha256 | ascii_downcase)"' "$dir/source-build.json" 2>/dev/null)" \
    || die "could not read $url"
  [[ "$recorded" == "$version $sha256" ]] \
    || die "formbricks/formbricks $commit records SDK Core $recorded, not $version $sha256"
}

check() {
  local recorded actual version commit work
  recorded="$(jq -er '.sha256' "$bundled_dir/mobile-build.json")"
  version="$(jq -er '.version' "$bundled_dir/mobile-build.json")"
  commit="$(jq -r '.commit // empty' "$bundled_dir/mobile-build.json")"
  actual="$(sha256_of "$bundled_dir/mobile.umd.cjs")"
  if [[ "$recorded" != "$actual" ]]; then
    die "the bundled SDK Core does not match mobile-build.json: recorded $recorded, file is $actual." \
      "Run tool/sdk_core/update_bundled_sdk_core.sh and commit both files."
  fi
  [[ -n "$commit" ]] || die "mobile-build.json has no commit. Run the update with --commit."
  work="$(mktemp -d)"
  # shellcheck disable=SC2064 # expand now: the trap runs after this function returns.
  trap "rm -rf -- '$work'" EXIT
  check_source "$commit" "$version" "$recorded" "$work"
  echo "The bundled SDK Core $version matches its recorded sha256 and formbricks/formbricks $commit."
}

update() {
  local manifest_url="$1" commit="$2" work copy version sha256 url file_url actual
  [[ -n "$commit" ]] || die "--commit <formbricks/formbricks commit> is required"
  [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || die "the commit must be 40 lower-case hex characters: $commit"
  [[ "$manifest_url" == https://* ]] || die "the manifest URL must be https: $manifest_url"
  work="$(mktemp -d)"
  # shellcheck disable=SC2064 # expand now: the trap runs after this function returns.
  trap "rm -rf -- '$work'" EXIT

  fetch "$manifest_url" "$work/manifest.json" || die "could not read the manifest at $manifest_url"
  copy="$(jq -ec --argjson protocol "$protocol" \
    '[.copies[]? | select(.protocol == $protocol)][0] // empty' "$work/manifest.json")" \
    || die "the manifest names no copy for protocol $protocol"
  version="$(jq -er '.version' <<<"$copy")"
  sha256="$(jq -er '.sha256' <<<"$copy" | tr '[:upper:]' '[:lower:]')"
  url="$(jq -er '.url' <<<"$copy")"
  [[ "$sha256" =~ ^[0-9a-f]{64}$ ]] || die "the manifest's sha256 is not a SHA-256: $sha256"

  file_url="$(resolve "$manifest_url" "$url")"
  [[ "$(origin_of "$file_url")" == "$(origin_of "$manifest_url")" ]] \
    || die "refused $file_url: the file must be on the manifest's origin"

  fetch "$file_url" "$work/mobile.umd.cjs" || die "could not download $file_url"
  actual="$(sha256_of "$work/mobile.umd.cjs")"
  [[ "$actual" == "$sha256" ]] \
    || die "SDK Core $version failed the hash check: the manifest says $sha256, the download is $actual"
  check_source "$commit" "$version" "$sha256" "$work"

  jq -n --arg version "$version" --arg sha256 "$sha256" --arg commit "$commit" \
    '{version: $version, sha256: $sha256, commit: $commit}' >"$work/mobile-build.json"
  mkdir -p "$bundled_dir"
  cp "$work/mobile.umd.cjs" "$work/mobile-build.json" "$bundled_dir/"
  echo "Bundled SDK Core $version ($sha256) from $file_url, built from formbricks/formbricks $commit"
}

mode=update
commit=""
manifest_url="$cloud_manifest"
while (($#)); do
  case "$1" in
    --check) mode=check && shift ;;
    --commit)
      [[ $# -ge 2 ]] || die "--commit needs a value"
      commit="$2" && shift 2
      ;;
    -h | --help) sed -n '2,20p' "$0" && exit 0 ;;
    -*) die "unknown option: $1" ;;
    *) manifest_url="$1" && shift ;;
  esac
done

case "$mode" in
  check) check ;;
  update) update "$manifest_url" "$commit" ;;
esac
