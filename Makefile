export ARCHS = arm64 arm64e
export TARGET = iphone:clang:16.5:15.0
INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = ZoneLongPress

ZoneLongPress_FILES = Tweak.x
ZoneLongPress_FRAMEWORKS = UIKit Foundation
ZoneLongPress_CFLAGS = -fobjc-arc -Os -Wno-unused-variable -Wno-unused-value -Wno-deprecated-declarations -Wno-nullability-completeness -Wno-unused-function -Wno-incompatible-pointer-types

include $(THEOS_MAKE_PATH)/tweak.mk
