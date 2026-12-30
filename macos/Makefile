CONFIGURATION ?= release
BUILD_DIR := .build/$(CONFIGURATION)
CLI_BIN := $(BUILD_DIR)/macmony-cli
APP_BIN := $(BUILD_DIR)/MacmonyApp
APP_BUNDLE := $(BUILD_DIR)/Macmony.app
MACMONY_BUNDLE_ID ?= org.macmony.app
MACMONY_CODESIGN_IDENTITY ?=
MACMONY_PROVISIONING_PROFILE ?=
MACMONY_NOTARY_PROFILE ?=
MACMONY_CODESIGN_OFFLINE ?= 0

.PHONY: build sign app notarize test clean

# Auto-detect signing identity:
#   1. Explicit MACMONY_CODESIGN_IDENTITY (including "-" for ad-hoc)
#   2. Local "Developer ID Application" certificate (enables Hardened Runtime + notarization)
#   3. Local "Apple Development" certificate (enables Hardened Runtime)
#   4. "-" ad-hoc fallback
define RESOLVE_SIGN_ENV
if [ -n "$(MACMONY_CODESIGN_IDENTITY)" ]; then \
	SIGN_ID="$(MACMONY_CODESIGN_IDENTITY)"; \
	SIGN_KIND="explicit"; \
else \
	IDENTITIES="$$(security find-identity -v -p codesigning 2>/dev/null || true)"; \
	DEV_ID_HASH="$$(printf '%s\n' "$$IDENTITIES" | awk '/"Developer ID Application:/ { print $$2; exit }')"; \
	APPLE_DEV_HASH="$$(printf '%s\n' "$$IDENTITIES" | awk '/"Apple Development:/ { print $$2; exit }')"; \
	if [ -n "$$DEV_ID_HASH" ]; then \
		SIGN_ID="$$DEV_ID_HASH"; \
		SIGN_KIND="developer-id"; \
	elif [ -n "$$APPLE_DEV_HASH" ]; then \
		SIGN_ID="$$APPLE_DEV_HASH"; \
		SIGN_KIND="apple-development"; \
	else \
		SIGN_ID="-"; \
		SIGN_KIND="ad-hoc"; \
	fi; \
fi; \
CODESIGN_EXTRA=""; \
if [ "$$SIGN_ID" != "-" ]; then \
	CODESIGN_EXTRA="--options runtime"; \
	if [ "$$SIGN_KIND" = "developer-id" ] && [ "$(MACMONY_CODESIGN_OFFLINE)" != "1" ]; then \
		CODESIGN_EXTRA="$$CODESIGN_EXTRA --timestamp"; \
	fi; \
fi; \
echo "[codesign] identity=$$SIGN_ID kind=$$SIGN_KIND flags=$$CODESIGN_EXTRA"
endef

build:
	swift build -c $(CONFIGURATION) --arch arm64

sign: build
	@set -e; \
	$(RESOLVE_SIGN_ENV); \
	codesign --force --sign "$$SIGN_ID" $$CODESIGN_EXTRA --entitlements entitlements.plist $(CLI_BIN); \
	codesign --force --sign "$$SIGN_ID" $$CODESIGN_EXTRA --entitlements entitlements.plist $(APP_BIN)

app: sign
	@set -e; \
	$(RESOLVE_SIGN_ENV); \
	mkdir -p $(APP_BUNDLE)/Contents/MacOS $(APP_BUNDLE)/Contents/Resources $(APP_BUNDLE)/Contents/Frameworks; \
	cp -f $(APP_BIN) $(APP_BUNDLE)/Contents/MacOS/MacmonyApp; \
	rm -rf $(APP_BUNDLE)/Contents/Resources/en.lproj $(APP_BUNDLE)/Contents/Resources/zh-Hans.lproj $(APP_BUNDLE)/Contents/Resources/Macmony_MacmonyApp.bundle $(APP_BUNDLE)/Contents/embedded.provisionprofile; \
	cp -R Sources/MacmonyApp/Resources/en.lproj $(APP_BUNDLE)/Contents/Resources/en.lproj; \
	cp -R Sources/MacmonyApp/Resources/zh-Hans.lproj $(APP_BUNDLE)/Contents/Resources/zh-Hans.lproj; \
	if [ -d $(BUILD_DIR)/Macmony_MacmonyApp.bundle ]; then \
		cp -R $(BUILD_DIR)/Macmony_MacmonyApp.bundle $(APP_BUNDLE)/Contents/Resources/Macmony_MacmonyApp.bundle; \
		codesign --force --sign "$$SIGN_ID" $(APP_BUNDLE)/Contents/Resources/Macmony_MacmonyApp.bundle; \
	fi; \
	if [ -f .build/vendor/virglrenderer/lib/libvirglrenderer.1.dylib ]; then \
		cp -f .build/vendor/virglrenderer/lib/libvirglrenderer.1.dylib $(APP_BUNDLE)/Contents/Frameworks/libvirglrenderer.1.dylib; \
		codesign --force --sign "$$SIGN_ID" $$CODESIGN_EXTRA $(APP_BUNDLE)/Contents/Frameworks/libvirglrenderer.1.dylib; \
	fi; \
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
		'  <key>CFBundleIdentifier</key><string>$(MACMONY_BUNDLE_ID)</string>' \
		'  <key>CFBundleName</key><string>Macmony</string>' \
		'  <key>CFBundlePackageType</key><string>APPL</string>' \
		'  <key>CFBundleShortVersionString</key><string>0.3.0</string>' \
		'  <key>CFBundleVersion</key><string>1</string>' \
		'  <key>LSMinimumSystemVersion</key><string>27.0</string>' \
		'  <key>NSHighResolutionCapable</key><true/>' \
		'  <key>NSLocationUsageDescription</key><string>Macmony uses your Mac'\''s location on demand when HarmonyOS apps request location services or to report your active Wi-Fi network name.</string>' \
		'  <key>NSLocationWhenInUseUsageDescription</key><string>Macmony uses your Mac'\''s location on demand when HarmonyOS apps request location services or to report your active Wi-Fi network name.</string>' \
		'  <key>NSMicrophoneUsageDescription</key><string>Macmony forwards audio from your Mac'\''s microphone to HarmonyOS PC when microphone input is enabled in Settings.</string>' \
		'  <key>NSCameraUsageDescription</key><string>Macmony accesses your Mac'\''s camera only when a HarmonyOS app actively starts camera capture and Camera Passthrough is enabled in Settings.</string>' \
		'</dict>' \
		'</plist>' > $(APP_BUNDLE)/Contents/Info.plist; \
	APP_ENTITLEMENTS="entitlements.plist"; \
	if [ "$$SIGN_ID" != "-" ]; then \
		USB_PROFILE="$$(printf '%s\n' \
			'import datetime, glob, os, plistlib, subprocess, sys' \
			'bundle_id, explicit = sys.argv[1], sys.argv[2]' \
			'cands = [explicit] if explicit else sorted(' \
			'    glob.glob(os.path.expanduser("~/Library/Developer/Xcode/UserData/Provisioning Profiles/*.provisionprofile"))' \
			'    + glob.glob(os.path.expanduser("~/Library/MobileDevice/Provisioning Profiles/*.provisionprofile"))' \
			')' \
			'now = datetime.datetime.now(datetime.timezone.utc)' \
			'for p in cands:' \
			'    if not p or not os.path.isfile(p): continue' \
			'    r = subprocess.run(["security", "cms", "-D", "-i", p], capture_output=True)' \
			'    if r.returncode != 0: continue' \
			'    try: d = plistlib.loads(r.stdout)' \
			'    except Exception: continue' \
			'    exp = d.get("ExpirationDate")' \
			'    if exp is not None:' \
			'        if exp.tzinfo is None: exp = exp.replace(tzinfo=datetime.timezone.utc)' \
			'        if exp < now: continue' \
			'    plats = d.get("Platform") or []' \
			'    if plats and not any(x in ("OSX", "macOS") for x in plats): continue' \
			'    ents = d.get("Entitlements") or {}' \
			'    if ents.get("com.apple.developer.accessory-access.usb") is not True: continue' \
			'    app_id = str(ents.get("com.apple.application-identifier", ""))' \
			'    if app_id and not (app_id.endswith("." + bundle_id) or app_id.endswith(".*")): continue' \
			'    print(p); break' \
		| python3 - "$(MACMONY_BUNDLE_ID)" "$(MACMONY_PROVISIONING_PROFILE)")"; \
		if [ -n "$$USB_PROFILE" ] && [ -f "$$USB_PROFILE" ]; then \
			cp -f "$$USB_PROFILE" $(APP_BUNDLE)/Contents/embedded.provisionprofile; \
			APP_ENTITLEMENTS="$(BUILD_DIR)/entitlements.usb.plist"; \
			python3 -c 'import plistlib, sys; d = plistlib.load(open(sys.argv[1], "rb")); d["com.apple.developer.accessory-access.usb"] = True; plistlib.dump(d, open(sys.argv[2], "wb"))' entitlements.plist "$$APP_ENTITLEMENTS"; \
			echo "[codesign] embedded USB provisioning profile: $$USB_PROFILE"; \
		else \
			echo "[codesign] no macOS USB accessory provisioning profile found for $(MACMONY_BUNDLE_ID); building without com.apple.developer.accessory-access.usb"; \
		fi; \
	fi; \
	codesign --force --sign "$$SIGN_ID" $$CODESIGN_EXTRA --entitlements "$$APP_ENTITLEMENTS" $(APP_BUNDLE)/Contents/MacOS/MacmonyApp; \
	codesign --force --sign "$$SIGN_ID" $$CODESIGN_EXTRA --entitlements "$$APP_ENTITLEMENTS" $(APP_BUNDLE)

notarize: app
	@if [ -z "$(MACMONY_NOTARY_PROFILE)" ]; then \
		echo "Error: set MACMONY_NOTARY_PROFILE=<notarytool-keychain-profile> (created via 'xcrun notarytool store-credentials')" >&2; \
		exit 2; \
	fi
	@set -e; \
	ZIP_PATH="$(BUILD_DIR)/Macmony-notarize.zip"; \
	rm -f "$$ZIP_PATH"; \
	ditto -c -k --keepParent $(APP_BUNDLE) "$$ZIP_PATH"; \
	xcrun notarytool submit "$$ZIP_PATH" --keychain-profile "$(MACMONY_NOTARY_PROFILE)" --wait; \
	xcrun stapler staple $(APP_BUNDLE); \
	rm -f "$$ZIP_PATH"; \
	spctl -a -vv -t exec $(APP_BUNDLE)

test:
	swift test --arch arm64

clean:
	swift package clean
