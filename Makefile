SHELL := /bin/bash
.DEFAULT_GOAL := pkg

PROJECT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
FLUTTER ?= flutter

# Keep the package version/build number in sync with pubspec.yaml.
VERSION ?= $(shell sed -n 's/^version: *\([^+ ]*\).*/\1/p' pubspec.yaml | head -n 1)
BUILD_NUMBER ?= $(shell sed -n 's/^version: *[^+]*+\([0-9]*\).*/\1/p' pubspec.yaml | head -n 1)
APP_NAME ?= Vision
BUNDLE_IDENTIFIER ?= ai.leaf.vision
PACKAGE_IDENTIFIER ?= ai.leaf.vision

# The runner can have multiple Xcode installations. Prefer the full Xcode
# installation over CommandLineTools; callers may override DEVELOPER_DIR.
XCODE_APP ?= $(firstword $(wildcard /Applications/Xcode.app /Applications/Xcode-*.app))
ifndef DEVELOPER_DIR
DEVELOPER_DIR := $(XCODE_APP)/Contents/Developer
endif
export DEVELOPER_DIR

APP_BUNDLE := $(PROJECT_DIR)/build/macos/Build/Products/Release/$(APP_NAME).app
PKG_ROOT := $(PROJECT_DIR)/build/pkgroot
PKG_COMPONENTS := $(PROJECT_DIR)/packaging/macos/vision-components.plist
PKG_DIR := $(PROJECT_DIR)/dist
PKG_FILE := $(PKG_DIR)/vision_$(VERSION)_darwin.pkg

.PHONY: all check-env macos pkg verify install open clean help

all: pkg

check-env:
	@command -v "$(FLUTTER)" >/dev/null || { echo "Flutter not found: $(FLUTTER)" >&2; exit 1; }
	@command -v pkgbuild >/dev/null || { echo "pkgbuild is required (install Xcode Command Line Tools)." >&2; exit 1; }
	@test -d "$(DEVELOPER_DIR)" || { echo "Full Xcode is required. Set DEVELOPER_DIR to Xcode.app/Contents/Developer." >&2; exit 1; }
	@DEVELOPER_DIR="$(DEVELOPER_DIR)" xcodebuild -version

macos: check-env
	@echo "Building $(APP_NAME).app ($(VERSION)+$(BUILD_NUMBER)) with Flutter..."
	@umask 022; cd "$(PROJECT_DIR)" && DEVELOPER_DIR="$(DEVELOPER_DIR)" "$(FLUTTER)" pub get --enforce-lockfile
	@umask 022; cd "$(PROJECT_DIR)" && DEVELOPER_DIR="$(DEVELOPER_DIR)" "$(FLUTTER)" build macos --release --build-name="$(VERSION)" --build-number="$(BUILD_NUMBER)"
	@test -d "$(APP_BUNDLE)" || { echo "Expected app bundle not found: $(APP_BUNDLE)" >&2; exit 1; }
	@echo "✓ App: $(APP_BUNDLE)"

pkg: macos
	@echo "Packaging $(APP_NAME).app as a macOS installer..."
	@rm -rf "$(PKG_ROOT)"
	@mkdir -p "$(PKG_ROOT)/Applications" "$(PKG_DIR)"
	@ditto --noqtn "$(APP_BUNDLE)" "$(PKG_ROOT)/Applications/$(APP_NAME).app"
	# CI/runner shells may use umask 077; app bundles must remain readable by
	# the logged-in user after Installer applies recommended ownership (root).
	@chmod -R a+rX "$(PKG_ROOT)"
	# Normalize signatures after permission changes, preserving the app sandbox entitlements.
	@tmp_entitlements=$$(mktemp); \
	  trap 'rm -f "$$tmp_entitlements"' EXIT; \
	  codesign -d --entitlements :- "$(PKG_ROOT)/Applications/$(APP_NAME).app" > "$$tmp_entitlements" 2>/dev/null; \
	  codesign --force --deep --entitlements "$$tmp_entitlements" --sign - "$(PKG_ROOT)/Applications/$(APP_NAME).app"
	@bundle_id=$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$(PKG_ROOT)/Applications/$(APP_NAME).app/Contents/Info.plist"); \
	  test "$$bundle_id" = "$(BUNDLE_IDENTIFIER)" || { echo "Bundle identifier mismatch: expected $(BUNDLE_IDENTIFIER), got $$bundle_id" >&2; exit 1; }
	@/usr/bin/pkgbuild --root "$(PKG_ROOT)" \
	  --component-plist "$(PKG_COMPONENTS)" \
	  --identifier "$(PACKAGE_IDENTIFIER)" \
	  --version "$(VERSION)" \
	  --install-location / \
	  --ownership recommended \
	  "$(PKG_FILE)"
	@chmod 644 "$(PKG_FILE)"
	@echo "✓ Package: $(PKG_FILE)"
	@echo "Install with: sudo installer -pkg '$(PKG_FILE)' -target /"

verify: pkg
	@echo "Checking package metadata, app signature and payload..."
	@signature_output=$$(pkgutil --check-signature "$(PKG_FILE)" 2>&1) || signature_status=$$?; \
	  printf '%s\n' "$$signature_output"; \
	  case "$$signature_output" in \
	    *"Status: no signature"*) echo "ℹ Installer package is unsigned (suitable for local testing; not a notarized distribution release)." ;; \
	    *"Status: signed by a certificate trusted by macOS"*) echo "✓ Installer package signature is trusted by macOS." ;; \
	    *) echo "Package signature validation failed (exit $${signature_status:-0})." >&2; exit 1 ;; \
	  esac
	@codesign --verify --deep --strict "$(PKG_ROOT)/Applications/$(APP_NAME).app"
	@bad_dir=$$(find "$(PKG_ROOT)/Applications/$(APP_NAME).app" -type d ! -perm -0005 -print -quit); \
	  test -z "$$bad_dir" || { echo "App directory is not accessible to standard users: $$bad_dir" >&2; exit 1; }
	@bad_file=$$(find "$(PKG_ROOT)/Applications/$(APP_NAME).app" -type f ! -perm -0004 -print -quit); \
	  test -z "$$bad_file" || { echo "App file is not readable by standard users: $$bad_file" >&2; exit 1; }
	@tmp_entitlements=$$(mktemp); \
	  trap 'rm -f "$$tmp_entitlements"' EXIT; \
	  codesign -d --entitlements :- "$(PKG_ROOT)/Applications/$(APP_NAME).app" > "$$tmp_entitlements" 2>/dev/null; \
	  entitlement=$$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.network.client' "$$tmp_entitlements"); \
	  test "$$entitlement" = "true" || { echo "App Sandbox outbound network entitlement is missing." >&2; exit 1; }; \
	  workspace_entitlement=$$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.files.user-selected.read-write' "$$tmp_entitlements"); \
	  test "$$workspace_entitlement" = "true" || { echo "App Sandbox user-selected workspace access entitlement is missing." >&2; exit 1; }; \
	  bookmark_entitlement=$$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.files.bookmarks.app-scope' "$$tmp_entitlements"); \
	  test "$$bookmark_entitlement" = "true" || { echo "App Sandbox app-scoped bookmark entitlement is missing." >&2; exit 1; }
	@pkgutil --payload-files "$(PKG_FILE)" | grep -E '(^|/)Applications/$(APP_NAME)\.app/Contents/Info\.plist$$' >/dev/null
	@tmp_dir=$$(mktemp -d); \
	  trap 'rm -rf "$$tmp_dir"' EXIT; \
	  pkgutil --expand "$(PKG_FILE)" "$$tmp_dir/expanded" >/dev/null; \
	  xmllint --noout "$$tmp_dir/expanded/PackageInfo"; \
	  grep -q 'identifier="$(PACKAGE_IDENTIFIER)"' "$$tmp_dir/expanded/PackageInfo"; \
	  grep -q 'version="$(VERSION)"' "$$tmp_dir/expanded/PackageInfo"
	@echo "✓ Package metadata, app signature and /Applications/$(APP_NAME).app payload verified"

install: pkg
	@sudo installer -pkg "$(PKG_FILE)" -target /
	@echo "✓ Installed /Applications/$(APP_NAME).app"

open:
	@open "/Applications/$(APP_NAME).app"

clean:
	@rm -rf "$(PKG_ROOT)" "$(PKG_FILE)"
	@echo "✓ Removed Vision package staging files"

help:
	@echo "Vision macOS packaging"
	@echo "  make macos     Build the Release .app"
	@echo "  make pkg       Build dist/vision_<version>_darwin.pkg (default)"
	@echo "  make verify    Build and inspect package metadata/payload"
	@echo "  make install   Build and install to /Applications (uses sudo)"
	@echo "  make open      Open /Applications/Vision.app"
	@echo "  make clean     Remove package staging/output"
	@echo ""
	@echo "Overrides: VERSION=1.0.0 BUILD_NUMBER=1 DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer"
