# OpenMinis — Theos application
#
# `make package` builds Minis.app and a .deb. This is the primary build now;
# src/ios/Minis.xcodeproj is kept only as a reference for the Xcode-only pieces
# (asset catalogs, extension targets).
#
# REQUIRES a Swift compiler on PATH. Theos' own toolchain directory ships
# clang/ld only (see $THEOS/toolchain/linux/iphone/bin), so swiftc must come
# from a Swift toolchain installation. There is no Swift toolchain for Alpine
# Linux / musl aarch64 — on an iSH device `make` stops at the preflight below
# with that exact message.
#
# Usage:
#   ISH_JIT=1 ./deps/build_ish.sh release     # once, builds libish*.a
#   make package                              # build + package
#   make clean

THEOS ?= /opt/theos
export THEOS

TARGET := iphone:clang:latest:16.0
ARCHS := arm64
INSTALL_TARGET_PROCESSES := Minis

# ---------------------------------------------------------------------------
# VAD remains OFF in this build (Xcode configs now target iOS 16.0).
#
# RealTimeCutVADLibrary's prebuilt RealTimeCutVADCXXLibrary.xcframework declares
# MinimumOSVersion 15.6, so an app that links/embeds it is refused by dyld on
# iOS 14/15 (and 15.0-15.5). The package is not an SPM dependency here, so the
# import has to be compiled out: -DIOS14_NO_VAD selects the stub in
# src/ios/Shared/Compat14/Compat14VAD.swift, where `VADWrapper.init?()` returns
# nil and VoiceActivityDetector.start() reports "Failed to initialize VAD" as a
# normal error. Voice playback/TTS are unaffected. See docs/IOS14_COMPAT.md §VAD
# for what it takes to bring VAD back (rebuild the xcframework at 14.0).
# ---------------------------------------------------------------------------

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME := Minis

# ---------------------------------------------------------------------------
# Sources — everything the app target compiles, tests and previews excluded.
# ---------------------------------------------------------------------------
# Extra @main entry points that belong to other bundles: AgentWidget is an
# app-extension target, ShareExtension/FileProvider are separate extension
# targets, MinisTestHost is the UI-test host app. Keeping them in the app
# target is a duplicate-main link error, so they are excluded here.
Minis_FILES := $(shell find src/ios -type f \
	\( -name '*.swift' -o -name '*.m' -o -name '*.mm' -o -name '*.c' \) \
	! -path '*/MinisTests/*' ! -path '*/MinisUITests/*' \
	! -path '*/AgentWidget/*' ! -path '*/ShareExtension/*' \
	! -path '*/FileProvider/*' ! -path '*/MinisTestHost/*' \
	! -path '*/Preview Content/*' ! -path '*/Vendor/*')

# ---------------------------------------------------------------------------
# Frameworks
# ---------------------------------------------------------------------------
Minis_FRAMEWORKS := Foundation UIKit SwiftUI Combine WebKit SafariServices \
	CoreGraphics CoreText CoreImage CoreServices CoreLocation CoreMotion \
	CoreMedia CoreVideo CoreAudio AVFoundation AudioToolbox MediaPlayer \
	Photos PhotosUI HealthKit HomeKit Contacts ContactsUI EventKit EventKitUI \
	MapKit Network NetworkExtension Security CryptoKit \
	LocalAuthentication StoreKit UserNotifications BackgroundTasks CoreML \
	Vision NaturalLanguage Speech UniformTypeIdentifiers LinkPresentation \
	QuickLook AVKit MessageUI SystemConfiguration MobileCoreServices \
	CoreSpotlight Intents CoreNFC DeviceCheck MetricKit OSLog \
	CoreTransferable QuartzCore Accelerate JavaScriptCore

Minis_PRIVATE_FRAMEWORKS := SpringBoardServices

Minis_CFLAGS := -fobjc-arc -DGUEST_ARM64=1 -DISH_GUEST_DEFINES=1
Minis_CCFLAGS := -fobjc-arc -DGUEST_ARM64=1
Minis_SWIFTFLAGS := -swift-version 5 -DGUEST_ARM64 -DTHEOS_SWIFT -DIOS14_NO_VAD

# ---------------------------------------------------------------------------
# iSH static libraries (meson output, built by deps/build_ish.sh)
# ---------------------------------------------------------------------------
ISH_LIB_DIR := $(THEOS_PROJECT_DIR)/deps/libs
# Weakly linked on purpose: these four frameworks postdate the historical iOS 14 floor.
# A plain -framework would make dyld refuse to load the app on iOS 14/15; a weak
# link leaves the symbol undefined and every call site is behind @available /
# #if canImport, so the class simply resolves to nil there.
Minis_LDFLAGS := -L$(ISH_LIB_DIR) -lish -lish_emu -lfakefs \
	-larchive -lsqlite3 -lz -lbz2 -llzma -lxml2 -liconv \
	-weak_framework ActivityKit \
	-weak_framework AppIntents \
	-weak_framework WeatherKit \
	-weak_framework AlarmKit

Minis_CODESIGN_FLAGS := -S$(THEOS_PROJECT_DIR)/src/ios/Minis.entitlements

# ---------------------------------------------------------------------------
# Resources
# ---------------------------------------------------------------------------
Minis_RESOURCE_DIRS := src/ios/Resources src/ios/Assets.xcassets
Minis_RESOURCE_FILES := src/ios/Info.plist src/ios/Localizable.xcstrings \
	src/ios/Launch\ Screen.storyboard

include $(THEOS_MAKE_PATH)/application.mk

# ---------------------------------------------------------------------------
# Preflight: fail early with an actionable message instead of 400 cryptic
# "swiftc: not found" lines.
# ---------------------------------------------------------------------------
preflight::
	@command -v swiftc >/dev/null 2>&1 || { \
		echo ""; \
		echo "  ✗ swiftc not found."; \
		echo "    Theos' Linux toolchain ships clang only; Swift needs a separate"; \
		echo "    toolchain. There is no musl/aarch64 build of Swift, so this"; \
		echo "    target cannot run on an iSH device."; \
		echo "    Run \`make package\` on macOS with Xcode, or on a Linux host with"; \
		echo "    an official Swift toolchain + an iOS SDK."; \
		echo ""; \
		exit 1; \
	}

before-all:: preflight

after-install::
	install.exec "killall -9 Minis || true"

# ---------------------------------------------------------------------------
# Extensions are separate bundles. Port them one at a time; each needs its own
# Info.plist, entitlements and install path under Minis.app/PlugIns.
# ---------------------------------------------------------------------------
# include extensions/ShareExtension.mk
# include extensions/FileProvider.mk
# include extensions/AgentWidget.mk
