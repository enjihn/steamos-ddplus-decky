CC ?= cc
PKG_CONFIG ?= pkg-config

TARGET ?= libasound_module_pcm_steamos_eac3.so
SOURCE ?= pcm_eac3.c
PACKAGES ?= alsa libavcodec libavutil
PRIVATE_RUNPATH ?=

CPPFLAGS += -DPIC $(shell $(PKG_CONFIG) --cflags $(PACKAGES))
CFLAGS += -O2 -g -fPIC
CFLAGS += -Wall -Wextra -Wformat=2 -Wshadow -Wpointer-arith
LDFLAGS += -shared -Wl,-z,defs -Wl,-soname,$(TARGET)
ifneq ($(strip $(PRIVATE_RUNPATH)),)
LDFLAGS += -Wl,--enable-new-dtags -Wl,-rpath,'$(PRIVATE_RUNPATH)'
endif
LDLIBS += $(shell $(PKG_CONFIG) --libs $(PACKAGES))

.PHONY: all clean

all: $(TARGET)

$(TARGET): $(SOURCE)
	$(CC) $(CPPFLAGS) $(CFLAGS) $(SOURCE) $(LDFLAGS) $(LDLIBS) -o $@

clean:
	$(RM) $(TARGET)
