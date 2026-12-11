GO ?= $(or $(shell command -v go),$(wildcard $(abspath .build/dev-go/go/bin/go)),go)
BUILD_DIR := .build
GO_TAGS := nowebtorrent
ifeq ($(PROFILE),probe)
BUILD_DIR := .build/probe
GO_TAGS += suimyaku_probe
SWIFT_FLAGS := -D SUIMYAKU_PROBE
endif
APP := $(BUILD_DIR)/Suimyaku.app
CONTENTS := $(APP)/Contents
HELPER := $(CONTENTS)/Helpers/SuimyakuWorker.app
LAUNCHER := $(HELPER)/Contents/MacOS/WorkerLauncher
WORKER := $(HELPER)/Contents/Helpers/suimyaku-worker
MAIN := $(CONTENTS)/MacOS/Suimyaku
SWIFT := $(wildcard app/Sources/*.swift)
SWIFT_HEADER := app/Config/Filesystem.h
GO_SRC := $(filter-out %_test.go,$(wildcard worker/cmd/suimyaku-worker/*.go))
export CGO_ENABLED := 0
.PHONY: build test smoke check run
build: $(BUILD_DIR)/signed

$(BUILD_DIR)/signed: Makefile $(MAIN) $(WORKER) $(LAUNCHER) app/Config/Inherit.entitlements app/Config/Main.entitlements app/Config/Worker.entitlements app/Config/WorkerInfo.plist app/Info.plist
	rm -f "$(CONTENTS)/Helpers/suimyaku-worker" "$(HELPER)/Contents/MacOS/suimyaku-worker"
	cp app/Config/WorkerInfo.plist "$(HELPER)/Contents/Info.plist"
	cp app/Info.plist "$(CONTENTS)/Info.plist"
ifeq ($(PROFILE),probe)
	plutil -replace CFBundleIdentifier -string dev.suimyaku.probe "$(CONTENTS)/Info.plist"
	plutil -replace CFBundleIdentifier -string dev.suimyaku.probe.worker "$(HELPER)/Contents/Info.plist"
	plutil -remove CFBundleURLTypes "$(CONTENTS)/Info.plist"
	plutil -remove CFBundleDocumentTypes "$(CONTENTS)/Info.plist"
endif
	codesign --force --sign - --options runtime --entitlements app/Config/Inherit.entitlements "$(WORKER)"
	codesign --force --sign - --options runtime --entitlements app/Config/Worker.entitlements "$(HELPER)"
	codesign --force --sign - --options runtime --entitlements app/Config/Main.entitlements "$(APP)"
	codesign --verify --deep --strict "$(APP)"
	touch $@

$(WORKER): $(GO_SRC) worker/go.mod worker/go.sum
	mkdir -p "$(@D)"
	cd worker && "$(GO)" build -trimpath -tags "$(GO_TAGS)" -o "$(abspath $@)" ./cmd/suimyaku-worker

$(LAUNCHER): worker/launcher/main.swift
	mkdir -p "$(@D)"
	xcrun swiftc -target $$(uname -m)-apple-macos14.0 "$<" -o "$@"

$(MAIN): Makefile $(SWIFT_HEADER) $(SWIFT)
	mkdir -p "$(@D)"
	xcrun swiftc -swift-version 6 -import-objc-header "$(SWIFT_HEADER)" -target $$(uname -m)-apple-macos14.0 $(SWIFT_FLAGS) -parse-as-library $(SWIFT) -o "$@"

test:
	cd worker && "$(GO)" test -tags nowebtorrent ./...
	cd worker && "$(GO)" test -tags "nowebtorrent suimyaku_probe" ./...

smoke:
	$(MAKE) PROFILE=probe build
	scripts/check-poc.sh ".build/probe/Suimyaku.app/Contents/MacOS/Suimyaku"
	python3 scripts/check-disconnect.py ".build/probe/Suimyaku.app/Contents/MacOS/Suimyaku"

check: test smoke transfer-checks

run: build
	open "$(APP)"

CHECK_APP := .build/TransferChecks.app
CHECK_BIN := $(CHECK_APP)/Contents/MacOS/TransferChecks
CHECK_TESTS := $(wildcard tests/*.swift)
CHECK_SRC := $(filter-out app/Sources/SuimyakuApp.swift app/Sources/TransfersView.swift,$(SWIFT))
.PHONY: transfer-checks
transfer-checks: $(CHECK_BIN)
	"$(CHECK_BIN)"

$(CHECK_BIN): Makefile $(SWIFT_HEADER) .build/signed $(CHECK_TESTS) $(CHECK_SRC)
	mkdir -p "$(@D)" "$(CHECK_APP)/Contents/Helpers"
	ditto "$(HELPER)" "$(CHECK_APP)/Contents/Helpers/SuimyakuWorker.app"
	cp app/Info.plist "$(CHECK_APP)/Contents/Info.plist"
	plutil -replace CFBundleExecutable -string TransferChecks "$(CHECK_APP)/Contents/Info.plist"
	plutil -replace CFBundleIdentifier -string dev.suimyaku.checks "$(CHECK_APP)/Contents/Info.plist"
	plutil -remove CFBundleURLTypes "$(CHECK_APP)/Contents/Info.plist"
	plutil -remove CFBundleDocumentTypes "$(CHECK_APP)/Contents/Info.plist"
	xcrun swiftc -swift-version 6 -import-objc-header "$(SWIFT_HEADER)" -target $$(uname -m)-apple-macos14.0 -parse-as-library $(CHECK_SRC) $(CHECK_TESTS) -o "$@"
	codesign --force --sign - --options runtime --entitlements app/Config/Main.entitlements "$(CHECK_APP)"

.PHONY: volume-checks
volume-checks: transfer-checks
	scripts/check-volumes.sh "$(CHECK_BIN)"
