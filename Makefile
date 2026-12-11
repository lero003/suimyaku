GO ?= go
APP := .build/Suimyaku.app
CONTENTS := $(APP)/Contents
WORKER := $(CONTENTS)/Helpers/suimyaku-worker
MAIN := $(CONTENTS)/MacOS/Suimyaku
SWIFT := $(wildcard app/Sources/*.swift)
GO_SRC := $(wildcard worker/cmd/suimyaku-worker/*.go)
export CGO_ENABLED := 0

.PHONY: build test smoke check run
build: $(CONTENTS)/Info.plist $(WORKER) $(MAIN)

$(CONTENTS)/Info.plist: app/Info.plist
	mkdir -p "$(@D)"
	cp "$<" "$@"

$(WORKER): $(GO_SRC) worker/go.mod
	mkdir -p "$(@D)"
	cd worker && $(GO) build -trimpath -tags nowebtorrent -o "$(abspath $@)" ./cmd/suimyaku-worker

$(MAIN): $(SWIFT)
	mkdir -p "$(@D)"
	xcrun swiftc -swift-version 6 -target $$(uname -m)-apple-macos14.0 -parse-as-library $(SWIFT) -o "$@"

test:
	cd worker && $(GO) test -tags nowebtorrent ./...

smoke: build
	"$(MAIN)" --check-worker

check: test smoke

run: build
	open "$(APP)"
