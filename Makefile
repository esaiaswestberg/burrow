.PHONY: build test app run icon dmg clean

# With only the Command Line Tools installed, swift-testing's macro plugin isn't
# on the default search path. Xcode toolchains (and CI) don't need this.
CLT_TESTING_PLUGINS := /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
ifneq ($(wildcard $(CLT_TESTING_PLUGINS)),)
ifeq ($(shell xcode-select -p 2>/dev/null),/Library/Developer/CommandLineTools)
TEST_FLAGS := -Xswiftc -plugin-path -Xswiftc $(CLT_TESTING_PLUGINS)
endif
endif

build:
	swift build

test:
	swift test $(TEST_FLAGS)

app:
	scripts/bundle.sh release

run: app
	open build/Burrow.app

# Redraws Support/AppIcon.icns (and the README's PNG) from scripts/make-icon.swift.
icon:
	swift scripts/make-icon.swift Support/AppIcon.icns docs/images/icon-1024.png
	sips -s format png --resampleWidth 256 docs/images/icon-1024.png --out docs/images/icon.png >/dev/null
	rm docs/images/icon-1024.png

# A DMG of the ad-hoc signed build/Burrow.app, for local testing only.
dmg: app
	scripts/make-dmg.sh build/Burrow.app build/Burrow.dmg

clean:
	rm -rf .build build
