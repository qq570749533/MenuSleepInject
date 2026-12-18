TARGET := iphone:clang:16.5:16.5
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = MenuSleepInject

MenuSleepInject_FILES = Tweak.x
MenuSleepInject_FRAMEWORKS = Foundation UIKit CoreFoundation
MenuSleepInject_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-incompatible-pointer-types -Wno-unused-variable -Wno-unused-function -Wno-unused-value

include $(THEOS_MAKE_PATH)/tweak.mk
