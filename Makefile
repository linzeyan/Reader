# NovelReader — SwiftUI iOS app
#
# Quick start after clone:
#   make setup      # install xcodegen (if needed) + generate NovelReader.xcodeproj
#   make test       # run the unit test suite (boots the simulator and leaves it running)
#   make run        # build, install, and launch the app on a simulator
#
# NovelReader.xcodeproj is generated from project.yml via xcodegen — it is not
# hand-edited and not committed. Edit project.yml, then `make generate`.

PROJECT   := NovelReader.xcodeproj
SCHEME    := NovelReader
CONFIGURATION := Debug
DERIVED   := build
# The long-running measurement gets a derived data directory of its own, because it is
# the one target somebody starts and then walks away from — and walking away means
# running `make test` while it is still going. Two xcodebuilds sharing one path do not
# queue: they delete each other's staging directories part way through. Measured, that
# cost a twenty-one minute run which reported "Executed 0 tests" and a result bundle it
# could not write, and it crashed the unit suite that collided with it — two failures
# that look like bugs and are not. Same rule as never sharing a target directory
# between two worktrees, for the same reason.
LIVE_DERIVED := build-live
APP       := $(DERIVED)/Build/Products/$(CONFIGURATION)-iphonesimulator/$(SCHEME).app
ARCHIVE   := $(DERIVED)/$(SCHEME).xcarchive
EXPORT    := $(DERIVED)/export
BUNDLE_ID := com.zeyanlin.novelreader
TEAM_ID   := NKJSLB6HBR
SIMULATOR ?= iPhone 17
# Heartbeat gap threshold for `make test-probe`, in milliseconds. Well under one 60fps
# frame by default: at the kit's historical 25ms a run of many small transactions is
# silent, and silence there is not the same as an idle main thread.
PROBE_GAP ?= 8
# Extra launch arguments for a probe run's A/B arm, e.g.
#   make test-probe PROBE_ARGS="-reader.mode paginated"
# Both arms are the same build; the app logs the arm it came up under.
PROBE_ARGS ?=
IPAD      ?= iPad Pro 13-inch (M5)

# The paired iPhone, addressed by UDID rather than name: a rename breaks a name,
# a UDID survives one. Read it out of `xcrun xctrace list devices` (the long
# hex form) — `xcrun devicectl list devices` prints CoreDevice's own UUID in its
# Identifier column, which is a different number and not what -destination wants.
#
# The device is not a spare simulator. It is an XR on iOS 18.7: an A12 against a
# host that runs the simulator on an M5 Max, which is the only place a frame
# budget this app has ever had trouble with is actually observable.
DEVICE_ID ?= 00008020-00192DA82128002E
DEVICE_APP := $(DERIVED)/Build/Products/$(CONFIGURATION)-iphoneos/$(SCHEME).app

# Which screens to shoot, as `simulator name=output folder`, comma separated
# (commas because device names contain spaces and parentheses).
#
# Only the largest of each family is *required* — App Store Connect scales
# 6.9" and 13" down to fill the smaller slots. The smaller phones are here
# because a scaled 6.9" shot is not what a 4.7" screen shows: the same page has
# fewer lines, shorter titles and a tighter shelf row, and that is the screen a
# buyer on that phone is being sold. Drop any entry whose slot the store no
# longer offers — that is a listing decision, not a build one.
#
# 5.5" (1242x2208) is absent because it cannot be shot: no device with that
# screen runs a current iOS, so no simulator for it exists.
SHOT_PHONES ?= iPhone 17 Pro Max=iphone-6.9,iPhone 11 Pro Max=iphone-6.5,iPhone SE (3rd generation)=iphone-4.7
SHOT_IPADS  ?= iPad Pro 13-inch (M5)=ipad-13
SHOT_LANGS  ?= zh-Hant zh-Hans en
SHOTS       ?= screenshots
# The status bar every shot and preview is taken under. Left alone it shows the
# hour the run happened to start and a simulator's empty signal dots — a detail
# nobody reads until it is the top of the first screenshot on the listing.
STATUS_BAR  ?= --time 9:41 --dataNetwork wifi --wifiMode active --wifiBars 3 \
	--cellularMode active --cellularBars 4 --operatorName '' \
	--batteryState discharging --batteryLevel 100

# The App Store preview is recorded on a simulator of its own: the walk changes a
# book's type settings, which would otherwise follow the screenshot run around. The
# 6.9" type because one 886x1920 video serves every iPhone slot, and the largest
# phone scales down to it with the least loss.
PREVIEW_SIM_NAME ?= Preview iPhone 17 Pro Max
PREVIEW_SIM_TYPE ?= iPhone 17 Pro Max
PREVIEWS         ?= previews

.DEFAULT_GOAL := help
.PHONY: help setup generate build test test-ui test-ui-live test-soak test-probe test-live test-live-feeds test-device run run-iphone run-ipad run-device open release archive ipa package clean screenshots shots-device previews

help: ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) \
		| awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-12s\033[0m %s\n", $$1, $$2}'

# --- Setup / housekeeping ---

setup: ## install xcodegen (if needed) and generate the Xcode project
	@which xcodegen > /dev/null || brew install xcodegen
	$(MAKE) generate

generate: ## regenerate NovelReader.xcodeproj from project.yml (source of truth)
	xcodegen generate

clean: ## Remove build artifacts
	rm -rf $(DERIVED)
	@xcodebuild -project $(PROJECT) -scheme $(SCHEME) clean >/dev/null 2>&1 || true

# --- App: requires the iOS simulator runtime ---

build: generate ## Compile the app for the simulator
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) \
		-destination 'generic/platform=iOS Simulator' \
		-derivedDataPath $(DERIVED) build

test: generate ## Run unit tests (XCTest)
	@xcrun simctl boot "$(SIMULATOR)" 2>/dev/null || true
	@# Tests need a concrete simulator; the generic destination is build-only.
	xcodebuild test -project $(PROJECT) \
		-scheme $(SCHEME) \
		-configuration $(CONFIGURATION) \
		-derivedDataPath $(DERIVED) \
		-destination 'platform=iOS Simulator,name=$(SIMULATOR)' \
		-only-testing:NovelReaderTests \
		-enableCodeCoverage YES

test-ui: generate ## Run the UI smoke walk (boots the app; no network needed)
	@xcrun simctl boot "$(SIMULATOR)" 2>/dev/null || true
	xcodebuild test -project $(PROJECT) \
		-scheme $(SCHEME) \
		-configuration $(CONFIGURATION) \
		-derivedDataPath $(DERIVED) \
		-destination 'platform=iOS Simulator,name=$(SIMULATOR)' \
		-only-testing:NovelReaderUITests

test-ui-live: generate ## Run the UI walk including the network-dependent read-a-book path
	@xcrun simctl boot "$(SIMULATOR)" 2>/dev/null || true
	TEST_RUNNER_NOVELREADER_LIVE=1 \
	xcodebuild test -project $(PROJECT) \
		-scheme $(SCHEME) \
		-configuration $(CONFIGURATION) \
		-derivedDataPath $(LIVE_DERIVED) \
		-destination 'platform=iOS Simulator,name=$(SIMULATOR)' \
		-only-testing:NovelReaderUITests

test-soak: generate ## Run the half-hour tap walk (worth it only with a probe kit in the app)
	@xcrun simctl boot "$(SIMULATOR)" 2>/dev/null || true
	@# Excluded from `make test-ui` on purpose: half an hour of taps, and on its own it
	@# only claims the page never stopped moving — which the short walks already ask for
	@# the price of a minute. Its real verdict is read out of the probe log afterwards.
	TEST_RUNNER_NOVELREADER_SOAK=1 \
	xcodebuild test -project $(PROJECT) \
		-scheme $(SCHEME) \
		-configuration $(CONFIGURATION) \
		-derivedDataPath $(DERIVED) \
		-destination 'platform=iOS Simulator,name=$(SIMULATOR)' \
		-only-testing:NovelReaderUITests/ReaderLongSessionTapTests/testAMultiHourReadingSessionCompressed

test-probe: generate ## Run the probe walk with the [DEBUG-ap1] heartbeat kit armed
	@xcrun simctl boot "$(SIMULATOR)" 2>/dev/null || true
	@# Drives taps with no XCUI queries between them — a query is an accessibility
	@# snapshot, which blocks the app's main thread for seconds, which is the very
	@# thing the probe measures. The verdict is the log, not the exit code:
	@#   xcrun simctl spawn "$(SIMULATOR)" log show --style compact \
	@#     --predicate 'eventMessage CONTAINS "[DEBUG-ap1]"' --last 15m
	TEST_RUNNER_NOVELREADER_PROBE=1 \
	TEST_RUNNER_READER_EXTRA_ARGS="-reader.probeGap $(PROBE_GAP) $(PROBE_ARGS)" \
	xcodebuild test -project $(PROJECT) \
		-scheme $(SCHEME) \
		-configuration $(CONFIGURATION) \
		-derivedDataPath $(DERIVED) \
		-destination 'platform=iOS Simulator,name=$(SIMULATOR)' \
		-only-testing:NovelReaderUITests/ReaderLongSessionTapTests/testProbeRunAtReadingPace

test-live: generate ## Run the opt-in live site checks (needs a network; slow)
	@xcrun simctl boot "$(SIMULATOR)" 2>/dev/null || true
	@# Excluded from `make test` on purpose: these fail on site redesigns and
	@# Cloudflare challenges, which must never turn a code regression green.
	@# TEST_RUNNER_ is xcodebuild's prefix for "pass this into the test process".
	TEST_RUNNER_NOVELREADER_LIVE=1 \
	xcodebuild test -project $(PROJECT) \
		-scheme $(SCHEME) \
		-configuration $(CONFIGURATION) \
		-derivedDataPath $(LIVE_DERIVED) \
		-destination 'platform=iOS Simulator,name=$(SIMULATOR)' \
		-only-testing:NovelReaderTests/LiveSiteTests \
		-only-testing:NovelReaderTests/LiveComicSiteTests

test-live-feeds: generate ## Time a cold subscribe to a real shelf of feeds (needs a network)
	@xcrun simctl boot "$(SIMULATOR)" 2>/dev/null || true
	@# Separate from `test-live`: that one needs the site rules a Debug build copies in
	@# from the notes repo, and this needs nothing but an internet connection. Its verdict
	@# is the report it prints, not the exit code — see LiveFeedTests.
	TEST_RUNNER_NOVELREADER_LIVE=1 \
	xcodebuild test -project $(PROJECT) \
		-scheme $(SCHEME) \
		-configuration $(CONFIGURATION) \
		-derivedDataPath $(LIVE_DERIVED) \
		-destination 'platform=iOS Simulator,name=$(SIMULATOR)' \
		-only-testing:NovelReaderTests/LiveFeedTests

# --- Device: requires the paired iPhone, awake and either cabled or on this network ---

test-device: generate ## Run the UI walk on the connected iPhone (see DEVICE_ID)
	@# Same walk as `make test-ui`, one destination away. -allowProvisioningUpdates
	@# is not optional here: a UI test installs two signed bundles, the app and the
	@# XCUITest runner, and the runner has no provisioning profile until Xcode is
	@# allowed to mint one.
	@#
	@# The phone connects over the local network, so it drops off whenever it sleeps
	@# or leaves the subnet. `xcrun devicectl list devices` reporting `available`
	@# is not the same as reachable — check tunnelState, or just plug it in.
	xcodebuild test -project $(PROJECT) \
		-scheme $(SCHEME) \
		-configuration $(CONFIGURATION) \
		-derivedDataPath $(DERIVED) \
		-destination 'platform=iOS,id=$(DEVICE_ID)' \
		-allowProvisioningUpdates \
		-only-testing:NovelReaderUITests

run-device: generate ## Build, then install & launch on the connected iPhone
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) \
		-configuration $(CONFIGURATION) \
		-destination 'platform=iOS,id=$(DEVICE_ID)' \
		-derivedDataPath $(DERIVED) \
		-allowProvisioningUpdates \
		build
	xcrun devicectl device install app --device $(DEVICE_ID) "$(DEVICE_APP)"
	xcrun devicectl device process launch --device $(DEVICE_ID) --terminate-existing $(BUNDLE_ID)

run: build ## Build, then install & launch on BOTH the iPhone and iPad simulators
	@# Target devices by name (not "booted") so both can run side by side.
	@xcrun simctl boot "$(SIMULATOR)" 2>/dev/null || true
	@xcrun simctl boot "$(IPAD)" 2>/dev/null || true
	open -a Simulator
	xcrun simctl install "$(SIMULATOR)" "$(APP)"
	xcrun simctl launch "$(SIMULATOR)" $(BUNDLE_ID)
	xcrun simctl install "$(IPAD)" "$(APP)"
	xcrun simctl launch "$(IPAD)" $(BUNDLE_ID)

run-iphone: build ## Build, then install & launch on the iPhone simulator only
	@xcrun simctl boot "$(SIMULATOR)" 2>/dev/null || true
	open -a Simulator
	xcrun simctl install "$(SIMULATOR)" "$(APP)"
	xcrun simctl launch "$(SIMULATOR)" $(BUNDLE_ID)

run-ipad: build ## Build, then install & launch on the iPad simulator only
	@xcrun simctl boot "$(IPAD)" 2>/dev/null || true
	open -a Simulator
	xcrun simctl install "$(IPAD)" "$(APP)"
	xcrun simctl launch "$(IPAD)" $(BUNDLE_ID)

# --- App Store screenshots ---

screenshots: generate ## Capture App Store screenshots (every language × every size in SHOT_PHONES/SHOT_IPADS)
	@# Fictional demo library (DemoSeed, Debug-only): the listing must not name
	@# a content source, since the app itself ships pointing at none.
	@# The list goes through a shell variable before it is split: device names
	@# contain parentheses, which the shell would try to parse if they arrived as
	@# literal text on the `for` line. Splitting an expansion never re-parses.
	@for lang in $(SHOT_LANGS); do \
		( entries='$(SHOT_PHONES),$(SHOT_IPADS)'; IFS=','; \
		for entry in $$entries; do \
			$(MAKE) --no-print-directory shots-device \
				DEVICE="$${entry%%=*}" LANG_ID=$$lang OUT="$(SHOTS)/$$lang/$${entry##*=}" || exit 1; \
		done ) || exit 1; \
	done
	@echo "screenshots → $(SHOTS)/"

shots-device:
	@rm -rf "$(DERIVED)/shots.xcresult" "$(OUT)"
	@mkdir -p "$(OUT)"
	@# Xcode only creates simulators for the devices it currently ships, while the
	@# store still has slots for smaller screens — and a name can exist on one
	@# runtime and not the next. The script picks the newest runtime that runs the
	@# device, creates the simulator there if it is missing, and hands back its
	@# UDID, so the destination cannot resolve to a runtime it is not on.
	@# Booted here rather than by xcodebuild, because the status bar can only be
	@# overridden on a running simulator, and the override outlives app launches.
	@udid=$$(python3 scripts/simulator_udid.py "$(DEVICE)") || exit 1; \
	echo "→ $(DEVICE) [$(LANG_ID)] $$udid"; \
	xcrun simctl bootstatus "$$udid" -b > /dev/null \
		&& xcrun simctl status_bar "$$udid" override $(STATUS_BAR) || exit 1; \
	TEST_RUNNER_NOVELREADER_SCREENSHOTS=1 \
	TEST_RUNNER_NOVELREADER_SHOT_LANG=$(LANG_ID) \
	xcodebuild test -project $(PROJECT) -scheme $(SCHEME) \
		-configuration $(CONFIGURATION) \
		-derivedDataPath $(DERIVED) \
		-resultBundlePath "$(DERIVED)/shots.xcresult" \
		-destination "id=$$udid" \
		-only-testing:NovelReaderUITests/ScreenshotTests \
		> "$(DERIVED)/shots.log" 2>&1 \
		|| { tail -40 "$(DERIVED)/shots.log"; exit 1; }
	@# Attachments come out under generated filenames; manifest.json carries the
	@# name the test gave each one, which is what makes the output reviewable.
	@xcrun xcresulttool export attachments \
		--path "$(DERIVED)/shots.xcresult" --output-path "$(OUT)" >/dev/null
	@python3 scripts/name_screenshots.py "$(OUT)"

previews: generate ## Record the App Store preview per SHOT_LANGS, and the product page's copy in site/img
	@# Built once for every language: each take is a `test-without-building`, so the
	@# recording holds the walk and not a compile.
	@xcodebuild build-for-testing -project $(PROJECT) -scheme $(SCHEME) \
		-configuration $(CONFIGURATION) -derivedDataPath $(DERIVED) \
		-destination 'generic/platform=iOS Simulator' \
		> "$(DERIVED)/previews-build.log" 2>&1 \
		|| { tail -40 "$(DERIVED)/previews-build.log"; exit 1; }
	@for lang in $(SHOT_LANGS); do \
		SIM_NAME='$(PREVIEW_SIM_NAME)' SIM_TYPE='$(PREVIEW_SIM_TYPE)' STATUS_BAR="$(STATUS_BAR)" \
		PROJECT=$(PROJECT) SCHEME=$(SCHEME) CONFIGURATION=$(CONFIGURATION) DERIVED=$(DERIVED) \
		python3 scripts/app_preview.py $$lang "$(PREVIEWS)/$$lang" --site "site/img/$$lang" || exit 1; \
	done
	@echo "previews → $(PREVIEWS)/ and site/img/*/preview.{mp4,webp}"

open: generate ## Open the project in Xcode
	open $(PROJECT)

# --- Release: signed App Store build (needs Xcode signed in to your Apple ID) ---

release: archive ipa ## Archive + export an uploadable .ipa

archive: generate ## Archive a signed Release build (auto signing)
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) \
		-configuration Release \
		-destination 'generic/platform=iOS' \
		-archivePath $(ARCHIVE) \
		-allowProvisioningUpdates \
		archive

ipa: ## Export an uploadable .ipa from the archive (run `make archive` first)
	@# Force the system rsync first: a Homebrew rsync in PATH breaks the IPA
	@# packaging step with "Copy failed" (extended-attributes incompatibility).
	PATH="/usr/bin:/bin:/usr/sbin:/sbin:$$PATH" xcodebuild -exportArchive \
		-archivePath $(ARCHIVE) \
		-exportOptionsPlist exportOptions.plist \
		-exportPath $(EXPORT) \
		-allowProvisioningUpdates
	@echo "IPA → $(EXPORT)/$(SCHEME).ipa  (upload via Transporter)"

package: archive ipa ## Archive + export an uploadable .ipa — needs a real teamID in exportOptions.plist
