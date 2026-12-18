CLANG ?= clang
LINK ?= lld-link
SBCL ?= sbcl
WARN = -std=c11 -Wall -Wextra -Werror
EFI_FLAGS = $(WARN) --target=x86_64-pc-windows-msvc -Oz -ffreestanding \
            -fshort-wchar -mno-red-zone -fno-stack-protector -fno-builtin

.PHONY: all test clean
all: build/BOOTX64.EFI

build:
	mkdir -p $@

build/%.obj: %.c boot.h efi.h | build
	$(CLANG) $(EFI_FLAGS) -c $< -o $@

build/BOOTX64.EFI: build/main.obj build/manifest.obj
	$(LINK) /subsystem:efi_application /entry:efi_main /nodefaultlib /machine:x64 /timestamp:0 /out:$@ $^

build/test-manifest: tests/test-manifest.c manifest.c boot.h | build
	$(CC) $(WARN) -O2 -I. tests/test-manifest.c manifest.c -o $@

test: all build/test-manifest
	cd .. && $(SBCL) --noinform --no-sysinit --no-userinit --script tests/test-bootloader.lisp
	build/test-manifest boot.sexp

build/init: tests/init.c | build
	$(CC) $(WARN) -Os -static -s $< -o $@

clean:
	rm -rf build
