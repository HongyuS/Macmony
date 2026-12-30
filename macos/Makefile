CONFIGURATION ?= release
BUILD_DIR := .build/$(CONFIGURATION)
CLI_BIN := $(BUILD_DIR)/macmony-cli
APP_BIN := $(BUILD_DIR)/MacmonyApp
APP_BUNDLE := $(BUILD_DIR)/Macmony.app

.PHONY: build sign app test clean

build:
	swift build -c $(CONFIGURATION) --arch arm64

sign: build
	codesign --force --sign - --entitlements entitlements.plist $(CLI_BIN)
	codesign --force --sign - --entitlements entitlements.plist $(APP_BIN)

app: sign
	mkdir -p $(APP_BUNDLE)/Contents/MacOS $(APP_BUNDLE)/Contents/Resources $(APP_BUNDLE)/Contents/Frameworks
	cp -f $(APP_BIN) $(APP_BUNDLE)/Contents/MacOS/MacmonyApp
	rm -rf $(APP_BUNDLE)/Contents/Resources/en.lproj $(APP_BUNDLE)/Contents/Resources/zh-Hans.lproj $(APP_BUNDLE)/Contents/Resources/Macmony_MacmonyApp.bundle
	cp -R Sources/MacmonyApp/Resources/en.lproj $(APP_BUNDLE)/Contents/Resources/en.lproj
	cp -R Sources/MacmonyApp/Resources/zh-Hans.lproj $(APP_BUNDLE)/Contents/Resources/zh-Hans.lproj
	if [ -d $(BUILD_DIR)/Macmony_MacmonyApp.bundle ]; then \
		cp -R $(BUILD_DIR)/Macmony_MacmonyApp.bundle $(APP_BUNDLE)/Contents/Resources/Macmony_MacmonyApp.bundle; \
		codesign --force --sign - $(APP_BUNDLE)/Contents/Resources/Macmony_MacmonyApp.bundle; \
	fi
	if [ -f .build/vendor/virglrenderer/lib/libvirglrenderer.1.dylib ]; then \
		cp -f .build/vendor/virglrenderer/lib/libvirglrenderer.1.dylib $(APP_BUNDLE)/Contents/Frameworks/libvirglrenderer.1.dylib; \
		codesign --force --sign - $(APP_BUNDLE)/Contents/Frameworks/libvirglrenderer.1.dylib; \
	fi
	printf '%s\n' \
		'<?xml version="1.0" encoding="UTF-8"?>' \
		'<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' \
		'<plist version="1.0">' \
		'<dict>' \
		'  <key>CFBundleDevelopmentRegion</key><string>en</string>' \
		'  <key>CFBundleLocalizations</key>' \
		'  <array>' \
		'    <string>en</string>' \
		'    <string>zh-Hans</string>' \
		'  </array>' \
		'  <key>CFBundleExecutable</key><string>MacmonyApp</string>' \
		'  <key>CFBundleIdentifier</key><string>org.macmony.app</string>' \
		'  <key>CFBundleName</key><string>Macmony</string>' \
		'  <key>CFBundlePackageType</key><string>APPL</string>' \
		'  <key>CFBundleShortVersionString</key><string>0.3.0</string>' \
		'  <key>CFBundleVersion</key><string>1</string>' \
		'  <key>LSMinimumSystemVersion</key><string>27.0</string>' \
		'  <key>NSHighResolutionCapable</key><true/>' \
		'</dict>' \
		'</plist>' > $(APP_BUNDLE)/Contents/Info.plist
	codesign --force --sign - --entitlements entitlements.plist $(APP_BUNDLE)/Contents/MacOS/MacmonyApp
	codesign --force --sign - --entitlements entitlements.plist $(APP_BUNDLE)

test:
	swift test --arch arm64

clean:
	swift package clean
