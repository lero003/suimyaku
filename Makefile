GO ?= $(or $(shell command -v go),$(wildcard $(abspath .build/dev-go/go/bin/go)),go)
BUILD_DIR := .build
GO_TAGS := nowebtorrent
ifeq ($(PROFILE),probe)
BUILD_DIR := .build/probe
GO_TAGS += suimyaku_probe
SWIFT_FLAGS := -D SUIMYAKU_PROBE
endif
ifeq ($(PROFILE),review)
BUILD_DIR := .build/review
SWIFT_FLAGS := -O
endif
ifeq ($(PROFILE),release)
BUILD_DIR := .build/release-build
SWIFT_FLAGS := -O
endif
APP := $(BUILD_DIR)/Suimyaku.app
CONTENTS := $(APP)/Contents
HELPER := $(CONTENTS)/Helpers/SuimyakuWorker.app
LAUNCHER := $(HELPER)/Contents/MacOS/WorkerLauncher
WORKER := $(HELPER)/Contents/Helpers/suimyaku-worker
MAIN := $(CONTENTS)/MacOS/Suimyaku
ICON := .build/Suimyaku.icns
SWIFT := $(wildcard app/Sources/*.swift)
SWIFT_HEADER := app/Config/Filesystem.h
GO_SRC := $(filter-out %_test.go,$(wildcard worker/cmd/suimyaku-worker/*.go))
export CGO_ENABLED := 0
.PHONY: build test smoke check run check-deps update-deps
build: $(BUILD_DIR)/signed

$(BUILD_DIR)/signed: Makefile LICENSE scripts/embed-build-info.py scripts/release-notices.py $(MAIN) $(WORKER) $(LAUNCHER) $(ICON) app/Config/Inherit.entitlements app/Config/DebugMain.entitlements app/Config/DebugWorker.entitlements app/Config/WorkerInfo.plist app/Info.plist
	rm -f "$(CONTENTS)/Helpers/suimyaku-worker" "$(HELPER)/Contents/MacOS/suimyaku-worker"
	mkdir -p "$(CONTENTS)/Resources"
	cp "$(ICON)" "$(CONTENTS)/Resources/Suimyaku.icns"
	cp LICENSE "$(CONTENTS)/Resources/Suimyaku-LICENSE.txt"
	cp app/Config/WorkerInfo.plist "$(HELPER)/Contents/Info.plist"
	cp app/Info.plist "$(CONTENTS)/Info.plist"
	python3 scripts/embed-build-info.py "$(GO)" "$(WORKER)" "$(CONTENTS)/Info.plist"
ifneq ($(PROFILE),probe)
	python3 scripts/worker-go.py "$(GO)" source "$(CONTENTS)/Resources/TorrentSource.zip"
	python3 scripts/release-notices.py --go "$(GO)" --output "$(CONTENTS)/Resources/ThirdPartyNotices.txt"
endif
ifeq ($(PROFILE),review)
	plutil -replace CFBundleIdentifier -string dev.suimyaku.review "$(CONTENTS)/Info.plist"
	plutil -replace CFBundleIdentifier -string dev.suimyaku.review.worker "$(HELPER)/Contents/Info.plist"
	plutil -remove CFBundleURLTypes "$(CONTENTS)/Info.plist"
	plutil -remove CFBundleDocumentTypes "$(CONTENTS)/Info.plist"
	plutil -remove UTImportedTypeDeclarations "$(CONTENTS)/Info.plist"
endif
ifeq ($(PROFILE),probe)
	cp app/Config/DebugWorker.entitlements "$(BUILD_DIR)/Probe.entitlements"
	/usr/libexec/PlistBuddy -c 'Add :com.apple.security.temporary-exception.files.home-relative-path.read-write array' -c 'Add :com.apple.security.temporary-exception.files.home-relative-path.read-write:0 string /Library/SuimyakuStaging/' "$(BUILD_DIR)/Probe.entitlements"
	plutil -replace CFBundleIdentifier -string dev.suimyaku.probe "$(CONTENTS)/Info.plist"
	plutil -replace CFBundleIdentifier -string dev.suimyaku.probe.worker "$(HELPER)/Contents/Info.plist"
	plutil -remove CFBundleURLTypes "$(CONTENTS)/Info.plist"
	plutil -remove CFBundleDocumentTypes "$(CONTENTS)/Info.plist"
endif
	codesign --force --sign - --options runtime --entitlements app/Config/Inherit.entitlements "$(WORKER)"
	codesign --force --sign - --options runtime --entitlements $(if $(filter probe,$(PROFILE)),"$(BUILD_DIR)/Probe.entitlements",app/Config/DebugWorker.entitlements) "$(HELPER)"
	codesign --force --sign - --options runtime --entitlements app/Config/DebugMain.entitlements "$(APP)"
	codesign --verify --deep --strict "$(APP)"
	touch "$(APP)"
ifeq ($(PROFILE),)
	-/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$(APP)" >/dev/null 2>&1
endif
	touch $@

$(ICON): assets/Suimyaku.png
	mkdir -p .build/Suimyaku.iconset
	sips -z 16 16     "$<" --out .build/Suimyaku.iconset/icon_16x16.png >/dev/null
	sips -z 32 32     "$<" --out .build/Suimyaku.iconset/icon_16x16@2x.png >/dev/null
	sips -z 32 32     "$<" --out .build/Suimyaku.iconset/icon_32x32.png >/dev/null
	sips -z 64 64     "$<" --out .build/Suimyaku.iconset/icon_32x32@2x.png >/dev/null
	sips -z 128 128   "$<" --out .build/Suimyaku.iconset/icon_128x128.png >/dev/null
	sips -z 256 256   "$<" --out .build/Suimyaku.iconset/icon_128x128@2x.png >/dev/null
	sips -z 256 256   "$<" --out .build/Suimyaku.iconset/icon_256x256.png >/dev/null
	sips -z 512 512   "$<" --out .build/Suimyaku.iconset/icon_256x256@2x.png >/dev/null
	sips -z 512 512   "$<" --out .build/Suimyaku.iconset/icon_512x512.png >/dev/null
	sips -z 1024 1024 "$<" --out .build/Suimyaku.iconset/icon_512x512@2x.png >/dev/null
	iconutil -c icns .build/Suimyaku.iconset -o "$@"
	rm -rf .build/Suimyaku.iconset

$(WORKER): $(GO_SRC) worker/go.mod worker/go.sum scripts/worker-go.py scripts/torrent-window.go scripts/torrent-hybrid.go scripts/torrent-upload.go Makefile
	mkdir -p "$(@D)"
	python3 scripts/worker-go.py "$(GO)" build -trimpath -tags "$(GO_TAGS)" -o "$(abspath $@)" ./cmd/suimyaku-worker

$(LAUNCHER): worker/launcher/main.swift Makefile
	mkdir -p "$(@D)"
	xcrun swiftc -target $$(uname -m)-apple-macos26.0 "$<" -o "$@"

$(MAIN): Makefile $(SWIFT_HEADER) $(SWIFT)
	mkdir -p "$(@D)"
	xcrun swiftc -swift-version 6 -import-objc-header "$(SWIFT_HEADER)" -target $$(uname -m)-apple-macos26.0 $(SWIFT_FLAGS) -parse-as-library $(SWIFT) -o "$@"

test:
	python3 -B tests/test_observe.py
	python3 -B tests/test_release_revision.py
	python3 -B scripts/benchmark/test_split.py
	python3 scripts/worker-go.py "$(GO)" test -tags nowebtorrent ./...
	python3 scripts/worker-go.py "$(GO)" test -tags "nowebtorrent suimyaku_probe" ./...

smoke:
	$(MAKE) PROFILE=probe build
	scripts/check-poc.sh ".build/probe/Suimyaku.app/Contents/MacOS/Suimyaku"
	python3 scripts/check-disconnect.py ".build/probe/Suimyaku.app/Contents/MacOS/Suimyaku"

check: test smoke transfer-checks selection-checks

run: build
	open "$(APP)"

.PHONY: release
release:
	GO="$(GO)" bash scripts/package-release.sh

check-deps:
	GO="$(GO)" scripts/update-deps.sh --check

update-deps:
	GO="$(GO)" scripts/update-deps.sh

CHECK_APP := .build/TransferChecks.app
CHECK_BIN := $(CHECK_APP)/Contents/MacOS/TransferChecks
CHECK_TESTS := $(wildcard tests/*.swift)
CHECK_SRC := $(filter-out app/Sources/SuimyakuApp.swift app/Sources/TransfersView.swift app/Sources/UI%.swift,$(SWIFT))
.PHONY: transfer-checks
transfer-checks: $(CHECK_BIN)
	"$(CHECK_BIN)"

$(CHECK_BIN): Makefile $(SWIFT_HEADER) $(BUILD_DIR)/signed $(CHECK_TESTS) $(CHECK_SRC)
	mkdir -p "$(@D)" "$(CHECK_APP)/Contents/Helpers"
	ditto "$(HELPER)" "$(CHECK_APP)/Contents/Helpers/SuimyakuWorker.app"
	cp app/Info.plist "$(CHECK_APP)/Contents/Info.plist"
	plutil -replace CFBundleExecutable -string TransferChecks "$(CHECK_APP)/Contents/Info.plist"
	plutil -replace CFBundleIdentifier -string dev.suimyaku.checks.local "$(CHECK_APP)/Contents/Info.plist"
	plutil -replace CFBundleIdentifier -string dev.suimyaku.checks.local.worker "$(CHECK_APP)/Contents/Helpers/SuimyakuWorker.app/Contents/Info.plist"
	codesign --force --sign - --options runtime --entitlements app/Config/DebugWorker.entitlements "$(CHECK_APP)/Contents/Helpers/SuimyakuWorker.app"
	plutil -remove CFBundleURLTypes "$(CHECK_APP)/Contents/Info.plist"
	plutil -remove CFBundleDocumentTypes "$(CHECK_APP)/Contents/Info.plist"
	# Exercise worker teardown with the same optimization as the distributed app.
	xcrun swiftc -O -swift-version 6 -D SUIMYAKU_CHECKS -import-objc-header "$(SWIFT_HEADER)" -target $$(uname -m)-apple-macos26.0 -parse-as-library $(CHECK_SRC) $(CHECK_TESTS) -o "$@"
	codesign --force --sign - --options runtime --entitlements app/Config/DebugMain.entitlements "$(CHECK_APP)"

.PHONY: volume-checks
volume-checks: transfer-checks
	scripts/check-volumes.sh "$(CHECK_BIN)"

# Standalone sandbox checks use a separate test bundle and root.
FD_DIR := .build/fdprobe
FD_APP := $(FD_DIR)/FDChecks.app
FD_HELPER := $(FD_APP)/Contents/Helpers/SuimyakuWorker.app
FD_WORKER := $(FD_HELPER)/Contents/Helpers/suimyaku-worker
.PHONY: fd-checks
fd-checks:
	mkdir -p "$(FD_DIR)"
	rm -rf "$(FD_APP)"
	mkdir -p "$(FD_APP)/Contents/MacOS" "$(FD_HELPER)/Contents/MacOS" "$(FD_HELPER)/Contents/Helpers"
	cp app/Info.plist "$(FD_APP)/Contents/Info.plist"
	plutil -replace CFBundleIdentifier -string dev.suimyaku.fdchecks "$(FD_APP)/Contents/Info.plist"
	plutil -replace CFBundleExecutable -string TransferChecks "$(FD_APP)/Contents/Info.plist"
	plutil -remove CFBundleURLTypes "$(FD_APP)/Contents/Info.plist"
	plutil -remove CFBundleDocumentTypes "$(FD_APP)/Contents/Info.plist"
	plutil -remove UTImportedTypeDeclarations "$(FD_APP)/Contents/Info.plist"
	cp app/Config/WorkerInfo.plist "$(FD_HELPER)/Contents/Info.plist"
	plutil -replace CFBundleIdentifier -string dev.suimyaku.fdchecks.worker "$(FD_HELPER)/Contents/Info.plist"
	sed 's/SuimyakuStaging/SuimyakuFDChecks/g' app/Config/DebugMain.entitlements > "$(FD_DIR)/Main.entitlements"
	sed 's/SuimyakuStaging/SuimyakuFDChecks/g' app/Config/DebugWorker.entitlements > "$(FD_DIR)/Worker.entitlements"
	/usr/libexec/PlistBuddy -c 'Delete :com.apple.security.network.client' -c 'Delete :com.apple.security.network.server' "$(FD_DIR)/Worker.entitlements"
	xcrun swiftc -swift-version 6 -D FD_CHECKS -import-objc-header "$(SWIFT_HEADER)" -target $$(uname -m)-apple-macos26.0 -parse-as-library $(CHECK_SRC) $(CHECK_TESTS) -o "$(FD_APP)/Contents/MacOS/TransferChecks"
	xcrun swiftc -target $$(uname -m)-apple-macos26.0 worker/launcher/main.swift -o "$(FD_HELPER)/Contents/MacOS/WorkerLauncher"
	"$(GO)" -C worker build -trimpath -tags suimyaku_probe -o "$(abspath $(FD_WORKER))" ./fdprobe
	codesign --force --sign - --options runtime --entitlements app/Config/Inherit.entitlements "$(FD_WORKER)"
	codesign --force --sign - --options runtime --entitlements "$(FD_DIR)/Worker.entitlements" "$(FD_HELPER)"
	codesign --force --sign - --options runtime --entitlements "$(FD_DIR)/Main.entitlements" "$(FD_APP)"
	codesign --verify --deep --strict "$(FD_APP)"
	"$(FD_APP)/Contents/MacOS/TransferChecks" --fd-probe

.PHONY: export-trial
export-trial: .build/export-trial
	@set -e; for format in v1 hybrid v2 hybrid v2 v1 v2 v1 hybrid; do .build/export-trial .build $$format; done

.build/export-trial: $(CHECK_SRC) $(SWIFT_HEADER) scripts/benchmark/Export.swift Makefile
	mkdir -p .build
	xcrun swiftc -O -swift-version 6 -import-objc-header "$(SWIFT_HEADER)" -target $$(uname -m)-apple-macos26.0 -parse-as-library $(CHECK_SRC) scripts/benchmark/Export.swift -o $@

.PHONY: selection-stress
selection-stress:
	mkdir -p .build/ui-tests
	xcrun swiftc -O -D SUIMYAKU_SELECTION_STRESS -swift-version 6 -import-objc-header "$(SWIFT_HEADER)" -target $$(uname -m)-apple-macos26.0 -parse-as-library $(filter-out app/Sources/SuimyakuApp.swift,$(SWIFT)) tests/ui/Selection.swift -o .build/ui-tests/selection-stress
	@log=.build/ui-tests/selection-stress.log; result=0; \
	.build/ui-tests/selection-stress > "$$log" 2>&1 || result=$$?; \
	cat "$$log"; echo "NSTableView warning lines: $$(grep -ic 'NSTableView' "$$log" || true)"; exit $$result

.PHONY: selection-checks
selection-checks:
	mkdir -p .build/ui-tests
	xcrun swiftc -swift-version 6 -import-objc-header "$(SWIFT_HEADER)" -target $$(uname -m)-apple-macos26.0 -parse-as-library $(filter-out app/Sources/SuimyakuApp.swift,$(SWIFT)) tests/ui/Selection.swift -o .build/ui-tests/selection
	.build/ui-tests/selection

.PHONY: journal-trial
journal-trial: .build/journal-trial
	.build/journal-trial

.build/journal-trial: $(CHECK_SRC) $(SWIFT_HEADER) scripts/benchmark/Journal.swift Makefile
	mkdir -p .build
	xcrun swiftc -O -swift-version 6 -import-objc-header "$(SWIFT_HEADER)" -target $$(uname -m)-apple-macos26.0 -parse-as-library $(CHECK_SRC) scripts/benchmark/Journal.swift -o $@
