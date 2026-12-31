CONFIGURATION ?= release
BUILD_DIR := .build/$(CONFIGURATION)
CLI_BIN := $(BUILD_DIR)/macmony-cli
APP_BIN := $(BUILD_DIR)/MacmonyApp
APP_BUNDLE := $(BUILD_DIR)/Macmony.app
DMG_PATH ?= $(BUILD_DIR)/Macmony.dmg
MACMONY_BUNDLE_ID ?= org.macmony.app
MACMONY_CODESIGN_IDENTITY ?=
MACMONY_PROVISIONING_PROFILE ?=
MACMONY_NOTARY_PROFILE ?=
MACMONY_CODESIGN_OFFLINE ?= 0
MACMONY_NOTARIZE_DMG ?= 0
MACMONY_VIRGL_LIB ?=
MACMONY_VIRGL_PREFIX ?=
MACMONY_VULKAN_LIB_DIR ?=
MACMONY_GUEST_RUNTIME_DIR ?=
MACMONY_REQUIRE_VULKAN ?= 0

.PHONY: build sign app dmg notarize notarize-dmg test clean

# Auto-detect signing identity:
#   1. Explicit MACMONY_CODESIGN_IDENTITY (including "-" for ad-hoc)
#   2. Local "Developer ID Application" certificate (enables Hardened Runtime + timestamp + notarization)
#   3. Local "Apple Development" certificate (enables Hardened Runtime)
#   4. "-" ad-hoc fallback
define RESOLVE_SIGN_ENV
IDENTITIES="$$(security find-identity -v -p codesigning 2>/dev/null || true)"; \
if [ -n "$(MACMONY_CODESIGN_IDENTITY)" ]; then \
	SIGN_ID="$(MACMONY_CODESIGN_IDENTITY)"; \
	if [ "$$SIGN_ID" = "-" ]; then \
		SIGN_KIND="ad-hoc"; \
	elif printf '%s\n' "$$IDENTITIES" | grep -F "$$SIGN_ID" | grep -q '"Developer ID Application:'; then \
		SIGN_KIND="developer-id"; \
	else \
		SIGN_KIND="explicit"; \
	fi; \
else \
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
DMG_CODESIGN_EXTRA=""; \
if [ "$$SIGN_ID" != "-" ]; then \
	CODESIGN_EXTRA="--options runtime"; \
	if [ "$$SIGN_KIND" = "developer-id" ] && [ "$(MACMONY_CODESIGN_OFFLINE)" != "1" ]; then \
		CODESIGN_EXTRA="$$CODESIGN_EXTRA --timestamp"; \
		DMG_CODESIGN_EXTRA="--timestamp"; \
	fi; \
fi; \
echo "[codesign] identity=$$SIGN_ID kind=$$SIGN_KIND flags=$$CODESIGN_EXTRA"
endef

# Build a clean signed UDZO DMG containing Macmony.app and an Applications symlink.
# Separated from the `dmg` target so `notarize-dmg` can package an already-stapled .app.
define PACKAGE_DMG_FROM_APP
$(RESOLVE_SIGN_ENV); \
if [ ! -d "$(APP_BUNDLE)" ]; then \
	echo "Error: $(APP_BUNDLE) does not exist; run 'make app' first" >&2; \
	exit 1; \
fi; \
STAGE_DIR="$$(mktemp -d "$${TMPDIR:-/tmp}/macmony-dmg.XXXXXX")"; \
trap 'rm -rf "$$STAGE_DIR"' EXIT; \
ditto "$(APP_BUNDLE)" "$$STAGE_DIR/Macmony.app"; \
ln -s /Applications "$$STAGE_DIR/Applications"; \
rm -f "$(DMG_PATH)"; \
hdiutil create -volname "Macmony" -srcfolder "$$STAGE_DIR" -ov -format UDZO -imagekey zlib-level=9 "$(DMG_PATH)"; \
codesign --force --sign "$$SIGN_ID" $$DMG_CODESIGN_EXTRA "$(DMG_PATH)"; \
codesign --verify --verbose=2 "$(DMG_PATH)"; \
ls -lh "$(DMG_PATH)"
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
	rm -rf \
		$(APP_BUNDLE)/Contents/Frameworks/* \
		$(APP_BUNDLE)/Contents/Resources/en.lproj \
		$(APP_BUNDLE)/Contents/Resources/zh-Hans.lproj \
		$(APP_BUNDLE)/Contents/Resources/Licenses \
		$(APP_BUNDLE)/Contents/Resources/AppIcon.icns \
		$(APP_BUNDLE)/Contents/Resources/vulkan \
		$(APP_BUNDLE)/Contents/Resources/GuestRuntime \
		$(APP_BUNDLE)/Contents/Resources/Macmony_MacmonyApp.bundle \
		$(APP_BUNDLE)/Contents/Resources/Macmony_MacmonyVMM.bundle \
		$(APP_BUNDLE)/Contents/embedded.provisionprofile; \
	cp -f $(APP_BIN) $(APP_BUNDLE)/Contents/MacOS/MacmonyApp; \
	chmod 755 $(APP_BUNDLE)/Contents/MacOS/MacmonyApp; \
	if ! otool -l $(APP_BUNDLE)/Contents/MacOS/MacmonyApp | awk '/cmd LC_RPATH/{f=1} f && /path /{print $$2; f=0}' | grep -qx '@executable_path/../Frameworks'; then \
		install_name_tool -add_rpath "@executable_path/../Frameworks" $(APP_BUNDLE)/Contents/MacOS/MacmonyApp; \
	fi; \
	cp -R Sources/MacmonyApp/Resources/en.lproj $(APP_BUNDLE)/Contents/Resources/en.lproj; \
	cp -R Sources/MacmonyApp/Resources/zh-Hans.lproj $(APP_BUNDLE)/Contents/Resources/zh-Hans.lproj; \
	if [ -f Sources/MacmonyApp/Resources/AppIcon.icns ]; then \
		cp -f Sources/MacmonyApp/Resources/AppIcon.icns $(APP_BUNDLE)/Contents/Resources/AppIcon.icns; \
	fi; \
	if [ -d Sources/MacmonyApp/Resources/Licenses ]; then \
		cp -R Sources/MacmonyApp/Resources/Licenses $(APP_BUNDLE)/Contents/Resources/Licenses; \
	fi; \
	if [ -d $(BUILD_DIR)/Macmony_MacmonyApp.bundle ]; then \
		cp -R $(BUILD_DIR)/Macmony_MacmonyApp.bundle $(APP_BUNDLE)/Contents/Resources/Macmony_MacmonyApp.bundle; \
		if [ -d Sources/MacmonyApp/Resources/Licenses ] && [ -d $(APP_BUNDLE)/Contents/Resources/Macmony_MacmonyApp.bundle/Contents/Resources ]; then \
			cp -R Sources/MacmonyApp/Resources/Licenses $(APP_BUNDLE)/Contents/Resources/Macmony_MacmonyApp.bundle/Contents/Resources/Licenses; \
		fi; \
		codesign --force --sign "$$SIGN_ID" $$DMG_CODESIGN_EXTRA $(APP_BUNDLE)/Contents/Resources/Macmony_MacmonyApp.bundle; \
	fi; \
	if [ -d $(BUILD_DIR)/Macmony_MacmonyVMM.bundle ]; then \
		cp -R $(BUILD_DIR)/Macmony_MacmonyVMM.bundle $(APP_BUNDLE)/Contents/Resources/Macmony_MacmonyVMM.bundle; \
		codesign --force --sign "$$SIGN_ID" $$DMG_CODESIGN_EXTRA $(APP_BUNDLE)/Contents/Resources/Macmony_MacmonyVMM.bundle; \
	else \
		echo "Error: $(BUILD_DIR)/Macmony_MacmonyVMM.bundle not found; MacmonyVMM resources are required" >&2; \
		exit 1; \
	fi; \
	bundle_arm64_dylib() { \
		src="$$1"; name="$$2"; ensure_loader_rpath="$$3"; \
		dst="$(APP_BUNDLE)/Contents/Frameworks/$$name"; \
		archs="$$(lipo -archs "$$src" 2>/dev/null || true)"; \
		case " $$archs " in \
			*" arm64 "*) ;; \
			*) echo "Error: $$src does not contain arm64 slice (archs: $$archs)" >&2; exit 1 ;; \
		esac; \
		if [ "$$archs" = "arm64" ]; then \
			cp -fL "$$src" "$$dst"; \
		else \
			lipo -thin arm64 "$$src" -output "$$dst"; \
		fi; \
		chmod 755 "$$dst"; \
		install_name_tool -id "@rpath/$$name" "$$dst"; \
		has_loader=0; \
		for rp in $$(otool -l "$$dst" | awk '/cmd LC_RPATH/{f=1} f && /path /{print $$2; f=0}'); do \
			if [ "$$rp" = "@loader_path" ]; then \
				has_loader=1; \
			else \
				install_name_tool -delete_rpath "$$rp" "$$dst"; \
			fi; \
		done; \
		if [ "$$ensure_loader_rpath" = "1" ] && [ "$$has_loader" = "0" ]; then \
			install_name_tool -add_rpath "@loader_path" "$$dst"; \
		fi; \
		for dep in $$(otool -L "$$dst" | tail -n +2 | awk '{print $$1}'); do \
			case "$$dep" in \
				/Users/*|/usr/local/*|/opt/homebrew/*|/Volumes/*) \
					echo "Error: non-portable dependency '$$dep' in bundled $$name" >&2; \
					exit 1 ;; \
			esac; \
		done; \
		codesign --force --sign "$$SIGN_ID" $$CODESIGN_EXTRA "$$dst"; \
		echo "[bundle] Frameworks/$$name (arm64, signed)"; \
	}; \
	VIRGL_SRC=""; \
	if [ -n "$(MACMONY_VIRGL_LIB)" ] && [ -f "$(MACMONY_VIRGL_LIB)" ]; then \
		VIRGL_SRC="$(MACMONY_VIRGL_LIB)"; \
	elif [ -n "$(MACMONY_VIRGL_PREFIX)" ] && [ -f "$(MACMONY_VIRGL_PREFIX)/lib/libvirglrenderer.1.dylib" ]; then \
		VIRGL_SRC="$(MACMONY_VIRGL_PREFIX)/lib/libvirglrenderer.1.dylib"; \
	elif [ -f ".build/vendor/virglrenderer/lib/libvirglrenderer.1.dylib" ]; then \
		VIRGL_SRC=".build/vendor/virglrenderer/lib/libvirglrenderer.1.dylib"; \
	fi; \
	if [ -n "$$VIRGL_SRC" ]; then \
		bundle_arm64_dylib "$$VIRGL_SRC" "libvirglrenderer.1.dylib" 1; \
	else \
		echo "[bundle] warning: libvirglrenderer.1.dylib not found (run ./Vendor/build_virglrenderer.sh or set MACMONY_VIRGL_LIB)"; \
	fi; \
	find_vulkan_dylib() { \
		libname="$$1"; \
		for dir in \
			"$(MACMONY_VULKAN_LIB_DIR)" \
			"$${VULKAN_SDK:+$$VULKAN_SDK/lib}" \
			"/usr/local/lib" \
			"/opt/homebrew/lib" \
			$$(ls -dt "$$HOME"/VulkanSDK/*/macOS/lib 2>/dev/null || true); do \
			if [ -n "$$dir" ] && [ -f "$$dir/$$libname" ]; then \
				printf '%s\n' "$$dir/$$libname"; \
				return 0; \
			fi; \
		done; \
		return 1; \
	}; \
	VK_LOADER_SRC="$$(find_vulkan_dylib libvulkan.1.dylib || true)"; \
	VK_KK_SRC="$$(find_vulkan_dylib libvulkan_kosmickrisp.dylib || true)"; \
	VK_MVK_SRC="$$(find_vulkan_dylib libMoltenVK.dylib || true)"; \
	if [ -n "$$VK_LOADER_SRC" ]; then \
		bundle_arm64_dylib "$$VK_LOADER_SRC" "libvulkan.1.dylib" 1; \
	elif [ "$(MACMONY_REQUIRE_VULKAN)" = "1" ]; then \
		echo "Error: libvulkan.1.dylib not found in Vulkan SDK, /usr/local/lib, or /opt/homebrew/lib" >&2; exit 1; \
	else \
		echo "[bundle] warning: libvulkan.1.dylib not found; app will depend on host Vulkan SDK"; \
	fi; \
	mkdir -p $(APP_BUNDLE)/Contents/Resources/vulkan/icd.d; \
	if [ -n "$$VK_KK_SRC" ]; then \
		bundle_arm64_dylib "$$VK_KK_SRC" "libvulkan_kosmickrisp.dylib" 0; \
		printf '%s\n' \
			'{' \
			'    "file_format_version": "1.0.0",' \
			'    "ICD": {' \
			'        "library_path": "../../../Frameworks/libvulkan_kosmickrisp.dylib",' \
			'        "api_version": "1.4.0"' \
			'    }' \
			'}' > $(APP_BUNDLE)/Contents/Resources/vulkan/icd.d/libkosmickrisp_icd.json; \
		echo "[bundle] Resources/vulkan/icd.d/libkosmickrisp_icd.json"; \
	elif [ "$(MACMONY_REQUIRE_VULKAN)" = "1" ]; then \
		echo "Error: libvulkan_kosmickrisp.dylib not found" >&2; exit 1; \
	else \
		echo "[bundle] warning: libvulkan_kosmickrisp.dylib not found"; \
	fi; \
	if [ -n "$$VK_MVK_SRC" ]; then \
		bundle_arm64_dylib "$$VK_MVK_SRC" "libMoltenVK.dylib" 0; \
		printf '%s\n' \
			'{' \
			'    "file_format_version": "1.0.0",' \
			'    "ICD": {' \
			'        "library_path": "../../../Frameworks/libMoltenVK.dylib",' \
			'        "api_version": "1.4.0",' \
			'        "is_portability_driver": true' \
			'    }' \
			'}' > $(APP_BUNDLE)/Contents/Resources/vulkan/icd.d/MoltenVK_icd.json; \
		echo "[bundle] Resources/vulkan/icd.d/MoltenVK_icd.json"; \
	elif [ "$(MACMONY_REQUIRE_VULKAN)" = "1" ]; then \
		echo "Error: libMoltenVK.dylib not found" >&2; exit 1; \
	else \
		echo "[bundle] warning: libMoltenVK.dylib not found"; \
	fi; \
	GUEST_RT_SRC=""; \
	if [ -n "$(MACMONY_GUEST_RUNTIME_DIR)" ]; then \
		if [ ! -d "$(MACMONY_GUEST_RUNTIME_DIR)" ]; then \
			echo "Error: MACMONY_GUEST_RUNTIME_DIR does not exist: $(MACMONY_GUEST_RUNTIME_DIR)" >&2; exit 1; \
		fi; \
		GUEST_RT_SRC="$(MACMONY_GUEST_RUNTIME_DIR)"; \
	elif [ -d ".build/vendor/guest-runtime" ]; then \
		GUEST_RT_SRC=".build/vendor/guest-runtime"; \
	fi; \
	if [ -n "$$GUEST_RT_SRC" ]; then \
		mkdir -p $(APP_BUNDLE)/Contents/Resources/GuestRuntime; \
		for artifact in Image initramfs.cpio.gz maintenance-initramfs.cpio.gz payload.tar.zst runtime-manifest.json; do \
			if [ -f "$$GUEST_RT_SRC/$$artifact" ]; then \
				cp -f "$$GUEST_RT_SRC/$$artifact" "$(APP_BUNDLE)/Contents/Resources/GuestRuntime/$$artifact"; \
				echo "[bundle] Resources/GuestRuntime/$$artifact"; \
			fi; \
		done; \
		if [ -n "$(MACMONY_GUEST_RUNTIME_DIR)" ] && { [ ! -f "$(APP_BUNDLE)/Contents/Resources/GuestRuntime/Image" ] || [ ! -f "$(APP_BUNDLE)/Contents/Resources/GuestRuntime/initramfs.cpio.gz" ]; }; then \
			echo "Error: MACMONY_GUEST_RUNTIME_DIR is missing Image or initramfs.cpio.gz" >&2; exit 1; \
		fi; \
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
		'  <key>CFBundleDisplayName</key><string>Macmony</string>' \
		'  <key>CFBundleExecutable</key><string>MacmonyApp</string>' \
		'  <key>CFBundleIconFile</key><string>AppIcon</string>' \
		'  <key>CFBundleIdentifier</key><string>$(MACMONY_BUNDLE_ID)</string>' \
		'  <key>CFBundleName</key><string>Macmony</string>' \
		'  <key>CFBundlePackageType</key><string>APPL</string>' \
		'  <key>CFBundleShortVersionString</key><string>0.3.0</string>' \
		'  <key>CFBundleVersion</key><string>1</string>' \
		'  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>' \
		'  <key>LSMinimumSystemVersion</key><string>27.0</string>' \
		'  <key>NSHighResolutionCapable</key><true/>' \
		'  <key>NSLocationUsageDescription</key><string>Macmony uses your Mac'\''s location on demand when HarmonyOS apps request location services or to report your active Wi-Fi network name.</string>' \
		'  <key>NSLocationWhenInUseUsageDescription</key><string>Macmony uses your Mac'\''s location on demand when HarmonyOS apps request location services or to report your active Wi-Fi network name.</string>' \
		'  <key>NSMicrophoneUsageDescription</key><string>Macmony forwards audio from your Mac'\''s microphone to HarmonyOS PC when microphone input is enabled in Settings.</string>' \
		'  <key>NSCameraUsageDescription</key><string>Macmony accesses your Mac'\''s camera only when a HarmonyOS app actively starts camera capture and Camera Passthrough is enabled in Settings.</string>' \
		'  <key>CFBundleDocumentTypes</key>' \
		'  <array>' \
		'    <dict>' \
		'      <key>CFBundleTypeName</key><string>HarmonyOS Application Package</string>' \
		'      <key>CFBundleTypeRole</key><string>Viewer</string>' \
		'      <key>CFBundleTypeIconFile</key><string>AppIcon</string>' \
		'      <key>CFBundleTypeExtensions</key>' \
		'      <array>' \
		'        <string>hap</string>' \
		'      </array>' \
		'      <key>LSHandlerRank</key><string>Alternate</string>' \
		'      <key>LSItemContentTypes</key>' \
		'      <array>' \
		'        <string>org.openharmony.hap</string>' \
		'      </array>' \
		'    </dict>' \
		'    <dict>' \
		'      <key>CFBundleTypeName</key><string>HarmonyOS Shared Package</string>' \
		'      <key>CFBundleTypeRole</key><string>Viewer</string>' \
		'      <key>CFBundleTypeIconFile</key><string>AppIcon</string>' \
		'      <key>CFBundleTypeExtensions</key>' \
		'      <array>' \
		'        <string>hsp</string>' \
		'      </array>' \
		'      <key>LSHandlerRank</key><string>Alternate</string>' \
		'      <key>LSItemContentTypes</key>' \
		'      <array>' \
		'        <string>org.openharmony.hsp</string>' \
		'      </array>' \
		'    </dict>' \
		'  </array>' \
		'  <key>UTImportedTypeDeclarations</key>' \
		'  <array>' \
		'    <dict>' \
		'      <key>UTTypeIdentifier</key><string>org.openharmony.hap</string>' \
		'      <key>UTTypeDescription</key><string>HarmonyOS Application Package</string>' \
		'      <key>UTTypeConformsTo</key>' \
		'      <array>' \
		'        <string>public.zip-archive</string>' \
		'        <string>public.data</string>' \
		'      </array>' \
		'      <key>UTTypeTagSpecification</key>' \
		'      <dict>' \
		'        <key>public.filename-extension</key>' \
		'        <array>' \
		'          <string>hap</string>' \
		'        </array>' \
		'        <key>public.mime-type</key>' \
		'        <array>' \
		'          <string>application/vnd.openharmony.hap</string>' \
		'        </array>' \
		'      </dict>' \
		'    </dict>' \
		'    <dict>' \
		'      <key>UTTypeIdentifier</key><string>org.openharmony.hsp</string>' \
		'      <key>UTTypeDescription</key><string>HarmonyOS Shared Package</string>' \
		'      <key>UTTypeConformsTo</key>' \
		'      <array>' \
		'        <string>public.zip-archive</string>' \
		'        <string>public.data</string>' \
		'      </array>' \
		'      <key>UTTypeTagSpecification</key>' \
		'      <dict>' \
		'        <key>public.filename-extension</key>' \
		'        <array>' \
		'          <string>hsp</string>' \
		'        </array>' \
		'        <key>public.mime-type</key>' \
		'        <array>' \
		'          <string>application/vnd.openharmony.hsp</string>' \
		'        </array>' \
		'      </dict>' \
		'    </dict>' \
		'  </array>' \
		'</dict>' \
		'</plist>' > $(APP_BUNDLE)/Contents/Info.plist; \
	plutil -lint $(APP_BUNDLE)/Contents/Info.plist; \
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

dmg: app
	@set -e; \
	$(PACKAGE_DMG_FROM_APP)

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
	spctl -a -vv -t exec $(APP_BUNDLE); \
	if [ "$(MACMONY_NOTARIZE_DMG)" = "1" ]; then \
		$(PACKAGE_DMG_FROM_APP); \
		xcrun notarytool submit "$(DMG_PATH)" --keychain-profile "$(MACMONY_NOTARY_PROFILE)" --wait; \
		xcrun stapler staple "$(DMG_PATH)"; \
		xcrun stapler validate "$(DMG_PATH)"; \
		spctl -a -vv -t open --context context:primary-signature "$(DMG_PATH)"; \
	fi

notarize-dmg: notarize
	@set -e; \
	if [ "$(MACMONY_NOTARIZE_DMG)" != "1" ]; then \
		$(PACKAGE_DMG_FROM_APP); \
		xcrun notarytool submit "$(DMG_PATH)" --keychain-profile "$(MACMONY_NOTARY_PROFILE)" --wait; \
		xcrun stapler staple "$(DMG_PATH)"; \
		xcrun stapler validate "$(DMG_PATH)"; \
		spctl -a -vv -t open --context context:primary-signature "$(DMG_PATH)"; \
	fi

test:
	swift test --arch arm64

clean:
	swift package clean
