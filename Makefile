.PHONY: build test app run clean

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

clean:
	rm -rf .build build
