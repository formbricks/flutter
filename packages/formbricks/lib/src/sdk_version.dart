/// The SDK release this build is: SDK Core sees it as `start.sdkVersion`.
///
/// Like the pubspec's `version:`, main keeps the placeholder and the Release
/// workflow writes the tag in (`tool/release/set_version_from_tag.sh`), so it
/// can't lag a release. A test checks the two stay equal.
const String sdkVersion = '0.0.0-dev';
