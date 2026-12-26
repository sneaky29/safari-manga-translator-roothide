TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e
THEOS_PACKAGE_SCHEME ?= roothide
INSTALL_TARGET_PROCESSES = MobileSafari

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = SafariMangaTranslator

SafariMangaTranslator_FILES = Tweak.x Sources/SMTInpaint.c Sources/SMTModels.m Sources/SMTContextStore.m Sources/SMTTranslatorService.m Sources/SMTImageProcessor.m
SafariMangaTranslator_CFLAGS = -ISources -O2 -Wno-deprecated-declarations -DDISABLE_ROOTLESS_COMPAT_WARNING
SafariMangaTranslator_OBJCFLAGS = -fobjc-arc
SafariMangaTranslator_FRAMEWORKS = UIKit Foundation CoreGraphics CoreText ImageIO Vision WebKit

include $(THEOS_MAKE_PATH)/tweak.mk
