# LaunchKit build. `make help` lists targets.
APP      := dist/LaunchKit.app
BIN      := .build/release
# The CLI lives in Resources: the filesystem is case-insensitive, so MacOS/launchkit would be MacOS/LaunchKit.
# Code signing identity. "-" = ad-hoc. Use your own to keep macOS privacy grants across rebuilds:
#   make app SIGN="Apple Development: Your Name (TEAMID)"
SIGN     ?= -
APPDIR   ?= $(HOME)/Applications
BINDIR   ?= /usr/local/bin
VERSION  := 0.1.0

.PHONY: help build test test-unit app install uninstall clean

help:
	@grep -E '^[a-z-]+:.*##' Makefile | sed 's/:.*## /\t/'

build: ## release build of the CLI and the app binary
	swift build -c release

test: ## unit tests + integration test against real launchd (temp dir, user domain only)
	swift test

test-unit: ## unit tests only, launchd is not touched
	LAUNCHKIT_SKIP_INTEGRATION=1 swift test

app: build ## assemble and sign dist/LaunchKit.app (contains the launchkit CLI too)
	rm -rf $(APP)
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	cp $(BIN)/LaunchKitApp $(APP)/Contents/MacOS/LaunchKit
	cp $(BIN)/launchkit $(APP)/Contents/Resources/launchkit
	sed 's/@VERSION@/$(VERSION)/' Info.plist > $(APP)/Contents/Info.plist
	codesign --force --sign "$(SIGN)" $(APP)/Contents/Resources/launchkit
	codesign --force --sign "$(SIGN)" $(APP)
	@echo "built $(APP)"

install: app ## copy the app to APPDIR and link the CLI into BINDIR
	mkdir -p "$(APPDIR)"
	rm -rf "$(APPDIR)/LaunchKit.app"
	cp -R $(APP) "$(APPDIR)/LaunchKit.app"
	ln -sf "$(APPDIR)/LaunchKit.app/Contents/Resources/launchkit" "$(BINDIR)/launchkit"
	@echo "installed: open '$(APPDIR)/LaunchKit.app'   |   launchkit status"

uninstall: ## remove the app and the CLI link (your config and generated plists are left alone)
	rm -rf "$(APPDIR)/LaunchKit.app"
	rm -f "$(BINDIR)/launchkit"

clean:
	rm -rf .build dist
