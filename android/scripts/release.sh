#!/usr/bin/env bash
# Cut an Android release build.
#
#   scripts/release.sh            next build of the current version (1.0.0 b1 -> 1.0.0 b2)
#   scripts/release.sh 1.0.1      next build under a new version (1.0.0 b2 -> 1.0.1 b3)
#
# The build number is the Android versionCode. It goes up by one every time and never resets.
#
# Bumps version.properties, requires a CHANGELOG.md section for the release, runs the unit tests,
# builds the signed AAB and APK, fails if either carries a server credential
# (scripts/check_release_secrets.py), commits, and tags android-v<version>-b<build>. Push yourself:
#   git push && git push origin android-v<version>-b<build>
set -euo pipefail
cd "$(dirname "$0")/.."

current_name=$(grep '^versionName=' version.properties | cut -d= -f2)
current_build=$(grep '^build=' version.properties | cut -d= -f2)
name="${1:-$current_name}"
[[ "$name" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Version must be MAJOR.MINOR.PATCH"; exit 1; }
build=$((current_build + 1))
tag="android-v${name}-b${build}"
git rev-parse -q --verify "refs/tags/$tag" >/dev/null && { echo "Tag $tag already exists"; exit 1; }
# The heading as literal text, not a pattern (the dots in a version would match anything): the
# whole line, or that followed by " — " and a date as the changelog writes it ("November 9, 2026").
# Nothing else after it: not an empty date, and not some other text.
heading="## [${name}] (build ${build})"
changelog_has_heading() {
  awk -v h="$heading" '
    $0 == h { found = 1 }
    index($0, h " — ") == 1 {
      date = substr($0, length(h " — ") + 1)
      if (date ~ /^(January|February|March|April|May|June|July|August|September|October|November|December) ([1-9]|[12][0-9]|3[01]), [0-9][0-9][0-9][0-9]$/) found = 1
    }
    END { exit !found }' "$1"
}
changelog_has_heading CHANGELOG.md || {
  echo "Add a '## [${name}] (build ${build})' section to android/CHANGELOG.md first."; exit 1; }
# The build must be exactly what the tag points at: nothing uncommitted anywhere in the
# repository except this release's changelog section (git prints paths from the repository root).
# Untracked files are listed whatever `status.showUntrackedFiles` says: a new source file not yet
# added would be built into the release without being in the tag.
status=$(git status --porcelain --untracked-files=all) || { echo "git status failed"; exit 1; }
# Exactly a modified android/CHANGELOG.md and nothing else; a rename that ends at that path is not it.
dirty=$(printf '%s\n' "$status" | grep -vE '^( M|M |MM) android/CHANGELOG\.md$' | grep -v '^$' || true)
[[ -z "$dirty" ]] || { echo "Commit or stash these first; a release is built from committed code only:"; echo "$dirty"; exit 1; }
[[ -f "${KOVA_KEYSTORE_PROPERTIES:-$HOME/.kova/keystore.properties}" ]] || { echo "Release keystore not found"; exit 1; }

# A failed build must not use up a build number.
trap 'git checkout HEAD -- version.properties' ERR
sed -i '' "s/^versionName=.*/versionName=${name}/; s/^build=.*/build=${build}/" version.properties
# No server credential may ship: Google REST/Gemini keys, Supabase secret or service_role keys,
# Mapbox secret tokens, in DEX, resources or assets. The Maps SDK key is allowed only in its
# manifest field. Gradle scans each archive as it is made (:app:scan*ReleaseSecrets) and fails
# the build; the scanner's own test runs first, and the copies are checked once more below.
python3 -I scripts/check_release_secrets.py --self-test
./gradlew --console=plain -q :app:testDebugUnitTest :app:bundleRelease :app:assembleRelease
python3 -I scripts/check_release_secrets.py --remove-on-failure app/build/outputs/bundle/release/app-release.aab app/build/outputs/apk/release/app-release.apk

mkdir -p release
cp app/build/outputs/bundle/release/app-release.aab "release/kova-${name}-b${build}.aab"
cp app/build/outputs/apk/release/app-release.apk "release/kova-${name}-b${build}.apk"

git add version.properties CHANGELOG.md
# Only these two files, whatever else is staged; and a commit that fails gives the number back too.
git commit -m "Android ${name} (build ${build})" -- version.properties CHANGELOG.md
trap - ERR
# A tag that cannot be made undoes the version commit (the changelog edit stays in the working tree).
git tag -a "$tag" -m "Kova Maps for Android ${name} (build ${build})" || {
  git reset -q --mixed HEAD~1 && git checkout HEAD -- version.properties
  echo "Tagging failed; the version commit was undone. release/kova-${name}-b${build}.* were built and can be deleted."; exit 1; }
echo "Built release/kova-${name}-b${build}.aab and tagged $tag"
