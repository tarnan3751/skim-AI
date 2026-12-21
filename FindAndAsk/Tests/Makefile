# Makefile for the Find and Ask command-line tests.
#
# Compiles the files tagged `pure` and `test` in the manifests under
# FindAndAsk/manifests/ into build/skask-tests and runs it.
#
#   make test                          all manifests
#   make test AREAS="shared retrieval" only these manifests
#   make test AREAS="shared client" FILTER=sse   only tests whose name contains "sse"
#   make syntax AREAS=...              clang -fsyntax-only on the same files
#   make list AREAS=...                print the files that would be compiled
#   make clean
#
# macOS: uses Xcode's clang with -fobjc-arc and -framework Foundation.
# Linux: uses clang with libobjc2 + gnustep-base (+ libdispatch) installed
#        under $(GNUSTEP_PREFIX) (default /opt/skask-gnustep); see
#        FindAndAsk/BUILDING.md for how that toolchain is built.

TESTS_DIR := $(patsubst %/,%,$(dir $(abspath $(lastword $(MAKEFILE_LIST)))))
ROOT      := $(abspath $(TESTS_DIR)/../..)
BUILD     := $(TESTS_DIR)/build
OBJDIR    := $(BUILD)/obj
BIN       := $(BUILD)/skask-tests

AREAS  ?=
FILTER ?=

FILES_SCRIPT := $(ROOT)/FindAndAsk/tools/skask-files.sh
LISTED  := $(shell sh "$(FILES_SCRIPT)" -r "$(ROOT)" -t pure,test $(AREAS) || echo __SKASK_MANIFEST_ERROR__)
ifneq ($(filter __SKASK_MANIFEST_ERROR__,$(LISTED)),)
$(error could not read manifests for AREAS="$(AREAS)"; see the message above)
endif
SOURCES := $(filter %.m %.c,$(LISTED))
OBJECTS := $(patsubst %,$(OBJDIR)/%.o,$(SOURCES))

# Every directory that holds a manifest-listed file or a header, so
# #import "SKAskFoo.h" works from tests and sources alike.
ALL_LISTED := $(shell sh "$(FILES_SCRIPT)" -r "$(ROOT)" -t header,source,pure,test)
INCLUDE_DIRS := $(sort $(ROOT)/FindAndAsk $(TESTS_DIR) $(patsubst %/,%,$(addprefix $(ROOT)/,$(dir $(ALL_LISTED)))))

UNAME := $(shell uname -s)

COMMON_FLAGS := -fobjc-arc -fblocks -fexceptions -fobjc-exceptions \
                -Wall -Wextra -Wno-unused-parameter -Wno-missing-field-initializers \
                -g -O0 $(addprefix -I,$(INCLUDE_DIRS))

ifeq ($(UNAME),Darwin)
CC         := clang
PLATFORM_CFLAGS  := -mmacosx-version-min=10.13 -Wunguarded-availability
PLATFORM_LDFLAGS := -framework Foundation
RUN_ENV    :=
else
GNUSTEP_PREFIX ?= /opt/skask-gnustep
CC         := clang
# gnustep-base marks block-based Foundation API (e.g. sortedArrayUsingComparator:)
# as "non portable" with a deprecation attribute; that is noise here.
PLATFORM_CFLAGS  := -fobjc-runtime=gnustep-2.2 -DGNUSTEP -DGNUSTEP_BASE_LIBRARY=1 \
                    -DGNUSTEP_RUNTIME=1 -D_NONFRAGILE_ABI=1 -D_NATIVE_OBJC_EXCEPTIONS \
                    -pthread -Wno-deprecated-declarations \
                    -I$(GNUSTEP_PREFIX)/include -include $(TESTS_DIR)/SKAskGNUstepCompat.h
LLD := $(shell command -v ld.lld 2>/dev/null)
PLATFORM_LDFLAGS := $(if $(LLD),-fuse-ld=lld) -pthread -rdynamic \
                    -L$(GNUSTEP_PREFIX)/lib -Wl,-rpath,$(GNUSTEP_PREFIX)/lib \
                    -lgnustep-base -lobjc -ldispatch -lm
RUN_ENV    :=
ifeq ($(wildcard $(GNUSTEP_PREFIX)/lib/libgnustep-base.so),)
$(warning No gnustep-base under $(GNUSTEP_PREFIX); set GNUSTEP_PREFIX=... (see FindAndAsk/BUILDING.md))
endif
endif

CFLAGS_ALL := $(COMMON_FLAGS) $(PLATFORM_CFLAGS) $(EXTRA_CFLAGS)

.PHONY: all test syntax list clean FORCE

all: $(BIN)

test: $(BIN)
	$(RUN_ENV) "$(BIN)" $(FILTER)

# Relink whenever the set of objects changes (different AREAS, new files).
$(BUILD)/objects.list: FORCE
	@mkdir -p "$(BUILD)"
	@printf '%s\n' $(OBJECTS) > "$@.new"
	@if cmp -s "$@.new" "$@"; then rm -f "$@.new"; else mv "$@.new" "$@"; fi

$(BIN): $(OBJECTS) $(BUILD)/objects.list
	@if [ -z "$(OBJECTS)" ]; then echo "no pure/test files for AREAS=\"$(AREAS)\"" >&2; exit 1; fi
	$(CC) -o "$@" $(OBJECTS) $(PLATFORM_LDFLAGS)

$(OBJDIR)/%.m.o: $(ROOT)/%.m
	@mkdir -p "$(dir $@)"
	$(CC) $(CFLAGS_ALL) -MMD -MP -c "$<" -o "$@"

$(OBJDIR)/%.c.o: $(ROOT)/%.c
	@mkdir -p "$(dir $@)"
	$(CC) $(filter-out -fobjc-arc -fobjc-exceptions,$(CFLAGS_ALL)) -MMD -MP -c "$<" -o "$@"

syntax:
	@status=0; for f in $(SOURCES); do \
	    echo "syntax $$f"; \
	    $(CC) $(CFLAGS_ALL) -fsyntax-only "$(ROOT)/$$f" || status=1; \
	done; exit $$status

list:
	@printf '%s\n' $(SOURCES)

clean:
	rm -rf "$(BUILD)"

FORCE:

-include $(OBJECTS:.o=.d)
