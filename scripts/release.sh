#!/usr/bin/env bash
# Builds a universal Release of Repo Monitor and zips it into tmp/release/.
# With --publish, also uploads a GitHub release for the current version and
# writes the Homebrew cask into $TAP_DIR (default: ../homebrew-tap).
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
out="$root/tmp/release"
publish=${1:-}

if [ "$publish" = --publish ] && ! git -C "$root" diff --quiet HEAD; then
    echo "Commit your changes first: a release must match a commit." >&2
    exit 1
fi

rm -rf "$out" && mkdir -p "$out"
if ! xcodebuild -project "$root/repo-monitor.xcodeproj" -scheme repo-monitor -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath "$out/DerivedData" build >"$out/xcodebuild.log" 2>&1; then
    tail -30 "$out/xcodebuild.log" >&2
    exit 1
fi

app="$out/DerivedData/Build/Products/Release/Repo Monitor.app"
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
zip="$out/Repo-Monitor-$version.zip"
ditto -c -k --keepParent "$app" "$zip"
sha=$(shasum -a 256 "$zip" | cut -d' ' -f1)
echo "Built $zip ($(lipo -archs "$app/Contents/MacOS/Repo Monitor"))"
echo "sha256 $sha"

[ "$publish" = --publish ] || exit 0

repo=$(gh repo view --json nameWithOwner -q .nameWithOwner)
gh release create "v$version" "$zip" --repo "$repo" --target "$(git -C "$root" rev-parse HEAD)" \
    --title "Repo Monitor $version" --notes "Install with \`brew install --cask emmaneugene/tap/repo-monitor\`."

tap="${TAP_DIR:-$root/../homebrew-tap}"
mkdir -p "$tap/Casks"
cat >"$tap/Casks/repo-monitor.rb" <<EOF
cask "repo-monitor" do
  version "$version"
  sha256 "$sha"

  url "https://github.com/$repo/releases/download/v#{version}/Repo-Monitor-#{version}.zip"
  name "Repo Monitor"
  desc "Menu bar app that monitors local Git repositories against their remotes"
  homepage "https://github.com/$repo"

  depends_on macos: ">= :sonoma"

  app "Repo Monitor.app"

  zap trash: [
    "~/Library/Application Support/repo-monitor",
    "~/Library/Preferences/com.emmaneugene.repo-monitor.plist",
  ]

  caveats <<~EOS
    Repo Monitor is not notarized yet, so macOS blocks the first launch.
    Allow it in System Settings › Privacy & Security, or run:
      xattr -dr com.apple.quarantine "#{appdir}/Repo Monitor.app"
  EOS
end
EOF
echo "Wrote $tap/Casks/repo-monitor.rb. Commit and push the tap to publish it."
