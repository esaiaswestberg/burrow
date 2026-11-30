#!/usr/bin/env bash
# Prints the Homebrew cask for a release, for the esaiaswestberg/homebrew-burrow tap.
#
# Usage: scripts/make-cask.sh <version> <Burrow-<version>.dmg> > Casks/burrow.rb
set -euo pipefail

VERSION="$1"
SHA256="$(shasum -a 256 "$2" | cut -d' ' -f1)"
BUNDLE_ID="io.github.esaiaswestberg.burrow"

cat <<EOF
cask "burrow" do
  version "$VERSION"
  sha256 "$SHA256"

  url "https://github.com/esaiaswestberg/burrow/releases/download/v#{version}/Burrow-#{version}.dmg"
  name "Burrow"
  desc "Menu bar app for SSH port tunnels"
  homepage "https://github.com/esaiaswestberg/burrow"

  livecheck do
    url :url
    strategy :github_latest
  end

  auto_updates true
  depends_on macos: ">= :sonoma"

  app "Burrow.app"

  uninstall quit: "$BUNDLE_ID"

  zap trash: [
    "~/.config/burrow",
    "~/Library/Caches/$BUNDLE_ID",
    "~/Library/HTTPStorages/$BUNDLE_ID",
    "~/Library/Preferences/$BUNDLE_ID.plist",
  ]
end
EOF
