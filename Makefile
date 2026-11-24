# Streamlink for iOS — build orchestration.
#
#   make project     generate Streamlink.xcodeproj (needs: brew install xcodegen)
#   make build       build for the iOS Simulator
#   make run         boot a simulator, install, and launch the app
#   make smoke       headless resolve test against a public HLS stream
#   make mac         ad-hoc signed Mac Catalyst Release build, zipped for any Mac
#   make noweb       build the iOS app without a web engine (no chat/login)
#   make tv-build    build the tvOS app for the Apple TV Simulator
#   make tv-run      boot the Apple TV Simulator, install, and launch
#   make tv-smoke    headless resolve + playback test in the Apple TV Simulator
#   make tv-deploy   build, install and launch on an Apple TV:
#                      make tv-deploy TVID=<device id> TEAM=<team id> [TV_CONFIG=Debug]
#
# Override the simulator with:  make run SIM="iPhone 17 Pro"

SIM     ?= iPhone 17
TV_SIM  ?= Apple TV 4K (4th generation)
TV_CONFIG ?= Release
SCHEME  ?= Streamlink
PROJECT ?= Streamlink.xcodeproj
BUNDLE  ?= com.agartner.streamlink
DERIVED ?= build
SMOKE_URL ?= hls://https://devstreaming-cdn.apple.com/videos/streaming/examples/img_bipbop_adv_example_fmp4/master.m3u8

.PHONY: all project build run smoke mac noweb tv-build tv-run tv-smoke tv-deploy clean distclean

all: project build

project:
	xcodegen generate

build:
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) \
	  -configuration Debug -sdk iphonesimulator \
	  -destination 'platform=iOS Simulator,name=$(SIM)' \
	  -derivedDataPath $(DERIVED) \
	  CODE_SIGN_IDENTITY="-" CODE_SIGNING_REQUIRED=NO AD_HOC_CODE_SIGNING_ALLOWED=YES \
	  build

run: build
	./scripts/run-sim.sh "$(SIM)" "$(BUNDLE)" "$(DERIVED)"

smoke: build
	./scripts/run-sim.sh "$(SIM)" "$(BUNDLE)" "$(DERIVED)" "$(SMOKE_URL)"

# Mac Catalyst app from catalyst.yml. The iOS app on a Mac ("Designed for iPad")
# only launches on Macs in the signing profile; this one is ad-hoc signed and
# universal, so it runs on any Mac. The project goes under $(DERIVED) so the
# main one stays iOS-only; INFOPLIST_FILE is absolute because the plist
# path is relative to the project's directory.
MAC_APP = $(DERIVED)/catalyst/Build/Products/Release-maccatalyst/Streamlink.app
mac:
	mkdir -p $(DERIVED)/catalyst-project
	xcodegen generate --spec catalyst.yml --project $(DERIVED)/catalyst-project --project-root .
	xcodebuild -project $(DERIVED)/catalyst-project/$(PROJECT) -scheme $(SCHEME) \
	  -configuration Release -destination 'generic/platform=macOS,variant=Mac Catalyst' \
	  -derivedDataPath $(DERIVED)/catalyst \
	  CODE_SIGN_IDENTITY="-" CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= \
	  INFOPLIST_FILE=$(CURDIR)/Generated/Streamlink-Info.plist \
	  build
	rm -f $(DERIVED)/Streamlink-mac.zip
	cd $(dir $(MAC_APP)) && zip -qry $(CURDIR)/$(DERIVED)/Streamlink-mac.zip Streamlink.app
	@echo "Zip: $(DERIVED)/Streamlink-mac.zip"

noweb:
	xcodebuild -project $(PROJECT) -scheme StreamlinkNoWeb \
	  -configuration Debug -sdk iphonesimulator \
	  -destination 'platform=iOS Simulator,name=$(SIM)' \
	  -derivedDataPath $(DERIVED)/noweb \
	  CODE_SIGN_IDENTITY="-" CODE_SIGNING_REQUIRED=NO AD_HOC_CODE_SIGNING_ALLOWED=YES \
	  build

TV_SIM_APP = $(DERIVED)/Build/Products/Debug-appletvsimulator/Streamlink.app
tv-build:
	xcodebuild -project $(PROJECT) -scheme StreamlinkTV \
	  -configuration Debug -sdk appletvsimulator \
	  -destination 'platform=tvOS Simulator,name=$(TV_SIM)' \
	  -derivedDataPath $(DERIVED) \
	  CODE_SIGN_IDENTITY="-" CODE_SIGNING_REQUIRED=NO AD_HOC_CODE_SIGNING_ALLOWED=YES \
	  build

tv-run: tv-build
	APP="$(TV_SIM_APP)" ./scripts/run-sim.sh "$(TV_SIM)" "$(BUNDLE)" "$(DERIVED)"

tv-smoke: tv-build
	APP="$(TV_SIM_APP)" ./scripts/run-sim.sh "$(TV_SIM)" "$(BUNDLE)" "$(DERIVED)" "$(SMOKE_URL)"

# TVID from `xcrun devicectl list devices`. The team is passed here, never
# committed (project.yml keeps it empty so anyone can sideload).
tv-deploy:
	@test -n "$(TVID)" -a -n "$(TEAM)" || { echo "usage: make tv-deploy TVID=<device id> TEAM=<team id>"; exit 1; }
	xcodebuild -project $(PROJECT) -scheme StreamlinkTV \
	  -configuration $(TV_CONFIG) -sdk appletvos -destination "id=$(TVID)" \
	  -derivedDataPath $(DERIVED) DEVELOPMENT_TEAM=$(TEAM) -allowProvisioningUpdates \
	  build
	xcrun devicectl device install app --device "$(TVID)" \
	  $(DERIVED)/Build/Products/$(TV_CONFIG)-appletvos/Streamlink.app
	xcrun devicectl device process launch --device "$(TVID)" $(BUNDLE)

clean:
	rm -rf $(DERIVED)

distclean: clean
	rm -rf $(PROJECT) Generated
