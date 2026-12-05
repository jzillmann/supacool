# Sensible defaults
.ONESHELL:
SHELL := bash
.SHELLFLAGS := -e -u -c -o pipefail
.DELETE_ON_ERROR:
MAKEFLAGS += --warn-undefined-variables
MAKEFLAGS += --no-builtin-rules

# Derived values (DO NOT TOUCH).
GHOSTTY_XCFRAMEWORK_PATH := Frameworks/GhosttyKit.xcframework
GHOSTTY_RESOURCE_PATH := Resources/ghostty
GHOSTTY_TERMINFO_PATH := Resources/terminfo
GHOSTTY_BUILD_OUTPUTS := $(GHOSTTY_XCFRAMEWORK_PATH) $(GHOSTTY_RESOURCE_PATH) $(GHOSTTY_TERMINFO_PATH)
SUBMODULE_PATHS := ThirdParty/ghostty Resources/git-wt
GHOSTTY_PATCHES := $(wildcard patches/ghostty-*.patch)
PROJECT_FILE_PATH := supacool.xcodeproj/project.pbxproj
SPM_CACHE_DIR := $(HOME)/Library/Caches/supacool-spm/SourcePackages
FORMAT ?= xcsift
VERSION ?=
BUILD ?=
XCODEBUILD_FLAGS ?=

# Output formatter pipe. Usage: make build-app FORMAT=xcpretty|xcsift|none.
ifeq ($(FORMAT),xcsift)
  FORMATTER = | mise exec -- xcsift -qw --format toon
else ifeq ($(FORMAT),xcpretty)
  ifeq (,$(shell command -v xcpretty 2>/dev/null))
    $(error xcpretty is not installed. Install it with: gem install xcpretty)
  endif
  FORMATTER = | xcpretty
else ifeq ($(FORMAT),none)
  FORMATTER =
else
  $(error Unknown FORMAT "$(FORMAT)". Use xcsift, xcpretty, or none)
endif
.DEFAULT_GOAL := help
.PHONY: build-ghostty-xcframework patch-ghostty repair-submodules ensure-submodules build-app run-app install-dev-build archive export-archive format lint check test bump-version bump-and-release log-stream

help:  # Display this help.
	@-+echo "Run make with one of the following targets:"
	@-+echo
	@-+grep -Eh "^[a-z-]+:.*#" Makefile | sed -E 's/^(.*:)(.*#+)(.*)/  \1 @@@ \3 /' | column -t -s "@@@"

build-ghostty-xcframework: ensure-submodules $(GHOSTTY_BUILD_OUTPUTS) # Build ghostty framework

repair-submodules: # Initialize or repair git submodules
	git submodule sync --recursive
	git submodule update --init --recursive --force --depth=1 -j 8 --progress || \
		git submodule update --init --recursive --force -j 8 --progress

ensure-submodules:
	@status="$$(git submodule status --recursive $(SUBMODULE_PATHS) 2>/dev/null || true)"; \
	if [ -z "$$status" ] \
		|| echo "$$status" | grep -qE '^[+-U]' \
		|| [ ! -f ThirdParty/ghostty/build.zig ] \
		|| [ ! -x Resources/git-wt/wt ]; then \
		echo "Submodules missing, mismatched, or incomplete; repairing..."; \
		$(MAKE) repair-submodules; \
	fi; \
	if [ ! -f ThirdParty/ghostty/build.zig ]; then \
		echo "error: ThirdParty/ghostty is missing build.zig after submodule repair"; \
		exit 1; \
	fi; \
	if [ ! -x Resources/git-wt/wt ]; then \
		echo "error: Resources/git-wt/wt is missing or not executable after submodule repair"; \
		exit 1; \
	fi

patch-ghostty: ensure-submodules # Apply Supacool's local patches to the ghostty submodule (idempotent)
	@# The submodule stays pinned to an upstream commit; these patches are applied
	@# on top at build time so `upstream-cherry-pick` and submodule bumps keep
	@# working. Each patch is skipped when it already applies in reverse, so a
	@# repeated build (or a `repair-submodules` that reset the tree) is a no-op.
	@for patch in $(GHOSTTY_PATCHES); do \
		if git -C ThirdParty/ghostty apply --reverse --check "$(CURDIR)/$$patch" >/dev/null 2>&1; then \
			echo "ghostty patch already applied: $$patch"; \
		elif git -C ThirdParty/ghostty apply "$(CURDIR)/$$patch"; then \
			echo "ghostty patch applied: $$patch"; \
			rm -rf $(GHOSTTY_BUILD_OUTPUTS); \
		else \
			echo "error: failed to apply $$patch to ThirdParty/ghostty"; \
			echo "       (rebase it after a submodule bump, see patches/README.md)"; \
			exit 1; \
		fi; \
	done

# The patch files are real prerequisites: editing one must rebuild the
# framework, which a patched-but-untracked submodule tree can't tell us.
$(GHOSTTY_BUILD_OUTPUTS): $(GHOSTTY_PATCHES) | patch-ghostty
	@# `xcodebuild -create-xcframework` REFUSES to write over an existing output,
	@# so an interrupted zig build (^C, a killed job, two builds racing) leaves a
	@# half-written macos/GhosttyKit.xcframework that makes every later build fail
	@# with a bare "process exited with code 70". Clear both ends first so the
	@# rule is always re-runnable.
	@rm -rf ThirdParty/ghostty/macos/GhosttyKit.xcframework
	@cd ThirdParty/ghostty && mise exec -- zig build -Doptimize=ReleaseFast -Demit-xcframework=true -Demit-macos-app=false -Dsentry=false -Demit-terminfo=true -Dxcframework-target=native
	rm -rf $(GHOSTTY_XCFRAMEWORK_PATH)
	rsync -a ThirdParty/ghostty/macos/GhosttyKit.xcframework Frameworks
	@src="ThirdParty/ghostty/zig-out/share/ghostty"; \
	dst="$(GHOSTTY_RESOURCE_PATH)"; \
	terminfo_src="ThirdParty/ghostty/zig-out/share/terminfo"; \
	terminfo_dst="$(GHOSTTY_TERMINFO_PATH)"; \
	mkdir -p "$$dst"; \
	rsync -a --delete "$$src/" "$$dst/"; \
	mkdir -p "$$terminfo_dst"; \
	rsync -a --delete "$$terminfo_src/" "$$terminfo_dst/"
	@# rsync -a keeps the source's old mtimes. Without this the outputs stay older
	@# than the patches, and every build re-runs zig once per output.
	@touch $(GHOSTTY_BUILD_OUTPUTS)

build-app: build-ghostty-xcframework # Build the macOS app (Debug)
	bash -o pipefail -c 'xcodebuild -project supacool.xcodeproj -scheme supacool -configuration Debug build -skipMacroValidation -clonedSourcePackagesDirPath "$(SPM_CACHE_DIR)" 2>&1 $(FORMATTER)'

run-app: build-app # Build then launch (Debug) with log streaming
	@settings="$$(xcodebuild -project supacool.xcodeproj -scheme supacool -configuration Debug -showBuildSettings -json 2>/dev/null)"; \
	build_dir="$$(echo "$$settings" | jq -r '.[0].buildSettings.BUILT_PRODUCTS_DIR')"; \
	product="$$(echo "$$settings" | jq -r '.[0].buildSettings.FULL_PRODUCT_NAME')"; \
	exec_name="$$(echo "$$settings" | jq -r '.[0].buildSettings.EXECUTABLE_NAME')"; \
	"$$build_dir/$$product/Contents/MacOS/$$exec_name"

install-dev-build: build-app # install dev build to /Applications
	@settings="$$(xcodebuild -project supacool.xcodeproj -scheme supacool -configuration Debug -showBuildSettings -json 2>/dev/null)"; \
	build_dir="$$(echo "$$settings" | jq -r '.[0].buildSettings.BUILT_PRODUCTS_DIR')"; \
	product="$$(echo "$$settings" | jq -r '.[0].buildSettings.FULL_PRODUCT_NAME')"; \
	src="$$build_dir/$$product"; \
	dst="/Applications/$$product"; \
	if [ ! -d "$$src" ]; then \
		echo "app not found: $$src"; \
		exit 1; \
	fi; \
	echo "copying $$src -> $$dst"; \
	rm -rf "$$dst"; \
	ditto "$$src" "$$dst"; \
	identity="$${SUPACOOL_SIGN_IDENTITY:-$$(security find-identity -v -p codesigning | sed -n 's/.*"\(Apple Development: .*\)"/\1/p' | head -1)}"; \
	if [ -n "$$identity" ]; then \
		echo "signing $$dst as $$identity"; \
		codesign --force --deep --preserve-metadata=entitlements --sign "$$identity" "$$dst"; \
	else \
		echo "no Apple Development identity found; $$dst stays ad-hoc signed"; \
	fi; \
	echo "installed $$dst"

# Release builds for daily driving. Debug is -Onone/-O0, which is a real cost
# once the board runs a large fleet: the hot path is ghostty's kqueue event loop
# multiplexing one PTY per session, and an unoptimized build multiplies that.
# ONLY_ACTIVE_ARCH=YES keeps this to the local arch — the universal binary is
# only needed for distribution (see `archive`).
#
# ENABLE_HARDENED_RUNTIME=NO is required for a LOCAL release build. The Release
# configuration enables the hardened runtime, which turns on library validation:
# every embedded framework must then be signed by the same Team ID as the main
# executable. A local build is ad-hoc signed and so has no Team ID at all, so dyld
# refuses to load Sparkle.framework and the app dies at launch with
# "Library not loaded … different Team IDs". `archive` keeps the hardened runtime
# because it signs with a real Developer ID, which notarization requires.
build-app-release: build-ghostty-xcframework # Build the macOS app (Release, optimized)
	bash -o pipefail -c 'xcodebuild -project supacool.xcodeproj -scheme supacool -configuration Release build -skipMacroValidation ONLY_ACTIVE_ARCH=YES ENABLE_HARDENED_RUNTIME=NO -clonedSourcePackagesDirPath "$(SPM_CACHE_DIR)" 2>&1 $(FORMATTER)'

run-app-release: build-app-release # Build then launch (Release)
	@settings="$$(xcodebuild -project supacool.xcodeproj -scheme supacool -configuration Release -showBuildSettings -json 2>/dev/null)"; \
	build_dir="$$(echo "$$settings" | jq -r '.[0].buildSettings.BUILT_PRODUCTS_DIR')"; \
	product="$$(echo "$$settings" | jq -r '.[0].buildSettings.FULL_PRODUCT_NAME')"; \
	exec_name="$$(echo "$$settings" | jq -r '.[0].buildSettings.EXECUTABLE_NAME')"; \
	"$$build_dir/$$product/Contents/MacOS/$$exec_name"

install-release-build: build-app-release # Install optimized build to /Applications
	@settings="$$(xcodebuild -project supacool.xcodeproj -scheme supacool -configuration Release -showBuildSettings -json 2>/dev/null)"; \
	build_dir="$$(echo "$$settings" | jq -r '.[0].buildSettings.BUILT_PRODUCTS_DIR')"; \
	product="$$(echo "$$settings" | jq -r '.[0].buildSettings.FULL_PRODUCT_NAME')"; \
	src="$$build_dir/$$product"; \
	dst="/Applications/$$product"; \
	if [ ! -d "$$src" ]; then \
		echo "app not found: $$src"; \
		exit 1; \
	fi; \
	echo "copying $$src -> $$dst"; \
	rm -rf "$$dst"; \
	ditto "$$src" "$$dst"; \
	identity="$${SUPACOOL_SIGN_IDENTITY:-$$(security find-identity -v -p codesigning | sed -n 's/.*"\(Apple Development: .*\)"/\1/p' | head -1)}"; \
	if [ -n "$$identity" ]; then \
		echo "signing $$dst as $$identity"; \
		codesign --force --deep --preserve-metadata=entitlements --sign "$$identity" "$$dst"; \
	else \
		echo "no Apple Development identity found; $$dst stays ad-hoc signed"; \
	fi; \
	echo "installed $$dst"

archive: build-ghostty-xcframework # Archive Release build for distribution
	bash -o pipefail -c 'xcodebuild -project supacool.xcodeproj -scheme supacool -configuration Release -archivePath build/supacool.xcarchive archive CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="$$APPLE_TEAM_ID" CODE_SIGN_IDENTITY="$$DEVELOPER_ID_IDENTITY_SHA" OTHER_CODE_SIGN_FLAGS="--timestamp" -skipMacroValidation -clonedSourcePackagesDirPath "$(SPM_CACHE_DIR)" $(XCODEBUILD_FLAGS) 2>&1 $(FORMATTER)'

export-archive: # Export xarchive
	bash -o pipefail -c 'xcodebuild -exportArchive -archivePath build/supacool.xcarchive -exportPath build/export -exportOptionsPlist build/ExportOptions.plist 2>&1 $(FORMATTER)'

# The test host carries a distinct bundle id and builds into its own
# DerivedData (build/dd-tests, gitignored). Both are required so a Supacool
# you already have running from the shared DerivedData can't block the test
# runner: LaunchServices keys the host app by bundle id, so a second app with
# the canonical id collides with the running one, and re-stamping the id in
# the *shared* DerivedData would rewrite the running app's Info.plist on disk.
# Isolating both leaves your live app untouched and the runner free to launch.
test: build-ghostty-xcframework # Run all tests
	bash -o pipefail -c 'xcodebuild test -project supacool.xcodeproj -scheme supacool -destination "platform=macOS" -derivedDataPath build/dd-tests PRODUCT_BUNDLE_IDENTIFIER=io.morethan.supacool.tests CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" -skipMacroValidation -parallel-testing-enabled NO -clonedSourcePackagesDirPath "$(SPM_CACHE_DIR)" 2>&1 $(FORMATTER)'

format: # Format code with swift-format (local only)
	swift-format -p --in-place --recursive --configuration ./.swift-format.json Supacool supacode supacodeTests

lint: # Lint code with swiftlint
	mise exec -- swiftlint --fix --quiet
	mise exec -- swiftlint lint --quiet --config .swiftlint.yml

check: format lint # Format and lint

log-stream: # Stream logs from the app via log stream
	log stream --predicate 'subsystem == "io.morethan.supacool"' --style compact --color always

bump-version: # Bump app version (usage: make bump-version [VERSION=x.x.x] [BUILD=123])
	@if [ -z "$(VERSION)" ]; then \
		current="$$(/usr/bin/awk -F' = ' '/MARKETING_VERSION = [0-9.]+;/{gsub(/;/,"",$$2);print $$2; exit}' "$(PROJECT_FILE_PATH)")"; \
		if [ -z "$$current" ]; then \
			echo "error: MARKETING_VERSION not found"; \
			exit 1; \
		fi; \
		major="$$(echo "$$current" | cut -d. -f1)"; \
		minor="$$(echo "$$current" | cut -d. -f2)"; \
		patch="$$(echo "$$current" | cut -d. -f3)"; \
		version="$$major.$$minor.$$((patch + 1))"; \
	else \
		if ! echo "$(VERSION)" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$$'; then \
			echo "error: VERSION must be in x.x.x format"; \
			exit 1; \
		fi; \
		version="$(VERSION)"; \
	fi; \
	if [ -z "$(BUILD)" ]; then \
		build="$$(/usr/bin/awk -F' = ' '/CURRENT_PROJECT_VERSION = [0-9]+;/{gsub(/;/,"",$$2);print $$2; exit}' "$(PROJECT_FILE_PATH)")"; \
		if [ -z "$$build" ]; then \
			echo "error: CURRENT_PROJECT_VERSION not found"; \
			exit 1; \
		fi; \
		build="$$((build + 1))"; \
	else \
		if ! echo "$(BUILD)" | grep -qE '^[0-9]+$$'; then \
			echo "error: BUILD must be an integer"; \
			exit 1; \
		fi; \
		build="$(BUILD)"; \
	fi; \
	sed -i '' "s/MARKETING_VERSION = [0-9.]*;/MARKETING_VERSION = $$version;/g" \
		"$(PROJECT_FILE_PATH)"; \
	sed -i '' "s/CURRENT_PROJECT_VERSION = [0-9]*;/CURRENT_PROJECT_VERSION = $$build;/g" \
		"$(PROJECT_FILE_PATH)"; \
	git add "$(PROJECT_FILE_PATH)"; \
	git commit -m "bump v$$version"; \
	git tag -s "v$$version" -m "v$$version"; \
	echo "version bumped to $$version (build $$build), tagged v$$version"

bump-and-release: bump-version # Bump version and push tags to trigger release
	git push --follow-tags
	@tag="$$(git describe --tags --abbrev=0)"; \
	repo="$$(gh repo view --json nameWithOwner -q .nameWithOwner)"; \
	prev="$$(gh release view --json tagName -q .tagName 2>/dev/null || echo '')"; \
	tmp="$$(mktemp)"; \
	if [ -n "$$prev" ]; then \
		gh api "repos/$$repo/releases/generate-notes" -f tag_name="$$tag" -f previous_tag_name="$$prev" --jq '.body' > "$$tmp"; \
	else \
		gh api "repos/$$repo/releases/generate-notes" -f tag_name="$$tag" --jq '.body' > "$$tmp"; \
	fi; \
	$${EDITOR:-vim} "$$tmp"; \
	gh release create "$$tag" --notes-file "$$tmp"; \
	rm -f "$$tmp"
