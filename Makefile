SBCL         ?= sbcl
CC           ?= cc
SBCL_HEAP_MB ?= 256
LILAC_INIT   ?= ../lilac-init
GENERIX_DIR  ?= ../generix
CL_SIDE2_DIR ?= $(GENERIX_DIR)/../cl-side2
REBUILD_SHIMS ?= 1
GENERIX_FONT_DIR ?= ../generix-font
GLISH_DIR    ?= ../glish
CADRLET_DIR  ?= ../cadrlet
SIDE2_BIN    ?= $(GENERIX_DIR)/../side2d/dist/side2d
SAMEBOY_LIB  ?= $(HOME)/Repos/SameBoy/build/lib/libsameboy.so
PERSONAL_GENERIX_DIR    ?= $(HOME)/Repos/personal-generix-config
PERSONAL_GENERIX_CONFIG ?= $(HOME)/.config/generix/config.lisp
NYXT_VERSION            ?= 5.2.0
NYXT_APPIMAGE           ?= $(HOME)/Downloads/Nyxt-$(NYXT_VERSION)-x86_64.AppImage
NYXT_CONFIG_DIR         ?= $(HOME)/.config/nyxt
HERBARIUM_CA_CERT       ?= $(HOME)/.config/lilac/watson-lan-caddy-ca.crt
AUTH_BIN     := build/lilac-auth
APPROVE_BIN  := build/lilac-approve
LOGD_BIN     := build/lilac-logd
HOSTD_BIN    := build/lilac-hostd
CTL_BIN      := build/lilac-ctl
SPLASH_BIN   := build/lilac-splash
INSTALL_BIN  := build/lilac-install
BUILD_BIN    := build/lilac-build
GENERIX_CORE := build/generix-desktop
GENERATION_FILES := generix-desktop bundle-manifest.sexp generix.asd lisp apps assets scripts build lib bin sources toolchain docs handbook
DESKTOP_GEN := image/desktop/mkosi.extra/var/lib/lilac/generations/desktop/gen-001
HARDWARE_GEN := image/hardware/mkosi.extra/var/lib/lilac/generations/desktop/gen-001
INITRD_IMG   := build/lilac-initrd.cpio.zst

.PHONY: test test-replica test-world-runtime build-auth build-logd build-hostd build-ctl build-install build-builder build-glish build-cadrlet build-generix-core build-bins build-initrd check-image-tools stage-minimal image-minimal image-minimal-fresh qemu-serial smoke-qemu-serial smoke-qemu-install stage-desktop image-desktop image-desktop-fresh qemu-desktop smoke-qemu-desktop stage-hardware image-hardware image-hardware-fresh qemu-hardware smoke-qemu-hardware stage-headless image-headless image-headless-fresh qemu-headless smoke-qemu-headless smoke-qemu-headless-update image boot-qemu clean

test: build-auth
	@test -x "$(LILAC_INIT)/build/cl-init" || $(MAKE) -C "$(LILAC_INIT)" all
	$(MAKE) test-splash
	$(SBCL) --noinform --no-sysinit --no-userinit --non-interactive --load tests/run-tests.lisp
	$(SBCL) --noinform --no-sysinit --no-userinit --non-interactive --eval '(require :asdf)' --eval '(asdf:load-asd (truename "cl-lblm.asd"))' --eval '(asdf:load-system "cl-lblm")' --load tests/test-power-audio.lisp
	$(SBCL) --noinform --no-sysinit --no-userinit --non-interactive --eval '(require :asdf)' --eval '(asdf:load-asd (truename "cl-lblm.asd"))' --eval '(asdf:load-system "cl-lblm")' --load tests/test-guests.lisp
	$(SBCL) --noinform --no-sysinit --no-userinit --non-interactive --eval '(require :asdf)' --eval '(asdf:load-asd (truename "cl-lblm.asd"))' --eval '(asdf:load-system "cl-lblm")' --load tests/test-auth-policy.lisp
	$(SBCL) --noinform --no-sysinit --no-userinit --non-interactive --eval '(require :asdf)' --eval '(asdf:load-asd (truename "cl-lblm.asd"))' --eval '(asdf:load-system "cl-lblm")' --load tests/test-session.lisp
	$(SBCL) --noinform --no-sysinit --no-userinit --non-interactive --eval '(require :asdf)' --eval '(asdf:load-asd (truename "cl-lblm.asd"))' --eval '(asdf:load-system "cl-lblm")' --load tests/test-build.lisp
	$(SBCL) --noinform --no-sysinit --no-userinit --non-interactive --eval '(require :asdf)' --eval '(asdf:load-asd (truename "cl-lblm.asd"))' --eval '(asdf:load-system "cl-lblm")' --load tests/test-registry.lisp
	$(SBCL) --noinform --no-sysinit --no-userinit --non-interactive --eval '(require :asdf)' --eval '(asdf:load-asd (truename "cl-lblm.asd"))' --eval '(asdf:load-system "cl-lblm")' --load tests/test-registry-cli.lisp
	$(SBCL) --noinform --no-sysinit --no-userinit --non-interactive --eval '(require :asdf)' --eval '(asdf:load-asd (truename "cl-lblm.asd"))' --eval '(asdf:load-system "cl-lblm")' --load tests/test-world-storage.lisp
	$(SBCL) --noinform --no-sysinit --no-userinit --non-interactive --eval '(require :asdf)' --eval '(asdf:load-asd (truename "cl-lblm.asd"))' --eval '(asdf:load-system "cl-lblm")' --load tests/test-world-client.lisp
	$(SBCL) --noinform --no-sysinit --no-userinit --non-interactive --eval '(require :asdf)' --eval '(asdf:load-asd (truename "cl-lblm.asd"))' --eval '(asdf:load-system "cl-lblm")' --load tests/test-epoch.lisp
	$(SBCL) --noinform --no-sysinit --no-userinit --non-interactive --eval '(require :asdf)' --eval '(asdf:load-asd (truename "cl-lblm.asd"))' --eval '(asdf:load-system "cl-lblm")' --load tests/test-host-release.lisp
	$(SBCL) --noinform --no-sysinit --no-userinit --non-interactive --eval '(require :asdf)' --eval '(asdf:load-asd (truename "cl-lblm.asd"))' --eval '(asdf:load-system "cl-lblm")' --load tests/test-local-swap.lisp
	$(SBCL) --noinform --no-sysinit --no-userinit --non-interactive --eval '(require :asdf)' --eval '(asdf:load-asd (truename "cl-lblm.asd"))' --eval '(asdf:load-system "cl-lblm")' --load tests/test-release.lisp
	$(SBCL) --noinform --no-sysinit --no-userinit --non-interactive --eval '(require :asdf)' --eval '(asdf:load-asd (truename "cl-lblm.asd"))' --eval '(asdf:load-system "cl-lblm")' --load tests/test-packages.lisp
	@if command -v age >/dev/null && command -v age-keygen >/dev/null || [ -n "$(LILAC_TEST_AGE_DIR)" ]; then \
		$(MAKE) test-replica; \
	else echo "SKIP private envelope tests (install age to run make test-replica)"; fi
	$(SBCL) --noinform --no-sysinit --no-userinit --non-interactive --load tests/test-generix-bridge.lisp
	./tests/test-sync-kernel.sh
	./tests/test-reform-lpc.sh
	./tests/test-pre-upgrade-snapshot.sh
	python3 tests/test-desktop-abi.py
	$(MAKE) test-z13-wifi

.PHONY: z13-wifi-kit test-z13-wifi
z13-wifi-kit: build/z13-wifi.sh
	cd build && sha256sum z13-wifi.sh > z13-wifi.sh.sha256

build/z13-wifi.sh: scripts/z13-wifi.sh.in scripts/lilac-sync-kernel
	mkdir -p build
	sed -e '/^# @sync-helper@$$/r scripts/lilac-sync-kernel' -e '/^# @sync-helper@$$/d' $< > $@.tmp
	bash -n $@.tmp
	chmod 755 $@.tmp
	mv $@.tmp $@

test-z13-wifi: z13-wifi-kit
	bash tests/test-z13-wifi.sh

test-replica:
	$(SBCL) --noinform --no-sysinit --no-userinit --non-interactive --eval '(require :asdf)' --eval '(asdf:load-asd (truename "cl-lblm.asd"))' --eval '(asdf:load-system "cl-lblm")' --load tests/test-replica.lisp

.PHONY: build-splash demo-splash preview-splash test-splash
SPLASH_LISP = $(SBCL) --dynamic-space-size $(SBCL_HEAP_MB) --noinform --no-sysinit --no-userinit --non-interactive --load splash/load.lisp

build-splash:
	mkdir -p build
	$(SPLASH_LISP) --eval '(sb-ext:save-lisp-and-die "$(SPLASH_BIN).tmp" :toplevel (function lilac-splash:main) :executable t :save-runtime-options t :compression (if (member :sb-core-compression *features*) t nil))'
	mv -f "$(SPLASH_BIN).tmp" "$(SPLASH_BIN)"

demo-splash: build-splash
	$(SPLASH_BIN) --demo

preview-splash:
	mkdir -p build
	$(SPLASH_LISP) --load splash/preview.lisp

test-splash:
	mkdir -p build
	$(SPLASH_LISP) --load tests/test-boot-splash.lisp

build-auth:
	mkdir -p build
	$(CC) -std=c11 -O2 -Wall -Wextra -Werror -D_GNU_SOURCE c/lilac_auth.c -lpam -o $(AUTH_BIN)
	$(CC) -std=c11 -O2 -Wall -Wextra -Werror -D_GNU_SOURCE -DLILAC_AUTH_LIBRARY c/lilac_auth.c c/lilac_approve.c -lpam -o $(APPROVE_BIN)

build-logd:
	mkdir -p build
	$(SBCL) --dynamic-space-size $(SBCL_HEAP_MB) --noinform --no-sysinit --no-userinit --non-interactive \
		--eval '(require :asdf)' \
		--eval '(require :sb-posix)' \
		--eval '(require :sb-bsd-sockets)' \
		--eval '(asdf:load-asd (merge-pathnames "cl-lblm.asd" (truename ".")))' \
		--eval '(asdf:load-system "cl-lblm")' \
		--eval '(sb-ext:save-lisp-and-die "$(LOGD_BIN).tmp" :toplevel (function cl-lblm:lilac-logd-cli-main) :executable t :save-runtime-options t :compression (if (member :sb-core-compression *features*) t nil))'
	mv -f "$(LOGD_BIN).tmp" "$(LOGD_BIN)"

build-hostd:
	mkdir -p build
	$(SBCL) --dynamic-space-size $(SBCL_HEAP_MB) --noinform --no-sysinit --no-userinit --non-interactive \
		--eval '(require :asdf)' \
		--eval '(require :sb-posix)' \
		--eval '(require :sb-bsd-sockets)' \
		--eval '(asdf:load-asd (merge-pathnames "cl-lblm.asd" (truename ".")))' \
		--eval '(asdf:load-system "cl-lblm")' \
		--eval '(sb-ext:save-lisp-and-die "$(HOSTD_BIN).tmp" :toplevel (function cl-lblm:lilac-hostd-cli-main) :executable t :save-runtime-options t :compression (if (member :sb-core-compression *features*) t nil))'
	mv -f "$(HOSTD_BIN).tmp" "$(HOSTD_BIN)"

# Avoid decompressing a whole Lisp core on every short-lived client invocation.
build-ctl:
	mkdir -p build
	$(SBCL) --dynamic-space-size $(SBCL_HEAP_MB) --noinform --no-sysinit --no-userinit --non-interactive \
		--eval '(require :asdf)' \
		--eval '(require :sb-posix)' \
		--eval '(require :sb-bsd-sockets)' \
		--eval '(asdf:load-asd (merge-pathnames "cl-lblm.asd" (truename ".")))' \
		--eval '(asdf:load-system "cl-lblm")' \
		--eval '(sb-ext:save-lisp-and-die "$(CTL_BIN).tmp" :toplevel (function cl-lblm:lilac-ctl-cli-main) :executable t :save-runtime-options t :compression nil)'
	mv -f "$(CTL_BIN).tmp" "$(CTL_BIN)"

build-install:
	mkdir -p build
	$(SBCL) --dynamic-space-size $(SBCL_HEAP_MB) --noinform --no-sysinit --no-userinit --non-interactive \
		--eval '(require :asdf)' \
		--eval '(require :sb-posix)' \
		--eval '(require :sb-bsd-sockets)' \
		--eval '(asdf:load-asd (merge-pathnames "cl-lblm.asd" (truename ".")))' \
		--eval '(asdf:load-system "cl-lblm")' \
		--eval '(sb-ext:save-lisp-and-die "$(INSTALL_BIN).tmp" :toplevel (function cl-lblm:lilac-install-cli-main) :executable t :save-runtime-options t :compression (if (member :sb-core-compression *features*) t nil))'
	mv -f "$(INSTALL_BIN).tmp" "$(INSTALL_BIN)"

build-builder:
	mkdir -p build
	$(SBCL) --dynamic-space-size $(SBCL_HEAP_MB) --noinform --no-sysinit --no-userinit --non-interactive \
		--eval '(require :asdf)' \
		--eval '(require :sb-posix)' \
		--eval '(require :sb-bsd-sockets)' \
		--eval '(asdf:load-asd (merge-pathnames "cl-lblm.asd" (truename ".")))' \
		--eval '(asdf:load-system "cl-lblm")' \
		--eval '(sb-ext:save-lisp-and-die "$(BUILD_BIN).tmp" :toplevel (function cl-lblm:lilac-build-cli-main) :executable t :save-runtime-options t :compression (if (member :sb-core-compression *features*) t nil))'
	mv -f "$(BUILD_BIN).tmp" "$(BUILD_BIN)"

build-bins: build-auth build-logd build-hostd build-ctl build-install build-builder

build-glish:
	@if [ -d "$(GLISH_DIR)" ]; then \
		if [ ! -x "$(GLISH_DIR)/build/glish" ] || [ ! -f "$(GLISH_DIR)/build/libglish_spawn.so" ]; then \
			$(MAKE) -C "$(GLISH_DIR)" SBCL_HEAP_MB=512 all; \
		fi; \
	fi

build-cadrlet: build-glish
	@if [ -d "$(CADRLET_DIR)" ]; then \
		if [ ! -x "$(CADRLET_DIR)/build/cadrlet" ] || [ ! -f "$(CADRLET_DIR)/build/libcadrlet_tty.so" ]; then \
			$(MAKE) -C "$(CADRLET_DIR)" CL_SIDE2_DIR="$(abspath $(CL_SIDE2_DIR))" GLISH_DIR="$(abspath $(GLISH_DIR))" SBCL_HEAP_MB=256 all; \
		fi; \
	fi

# Build the same source-complete generation for mkosi and registry distribution.
# Keep the old executable path usable through the link into its complete tree.
build-generix-core: build-builder
	CL_SIDE2_DIR="$(abspath $(CL_SIDE2_DIR))" $(BUILD_BIN) desktop \
		--id gen-001 --output "$(CURDIR)/build/gen-001.tar.zst" \
		--generix-dir "$(abspath $(GENERIX_DIR))" --lilac-os-dir "$(CURDIR)" \
		--side2-bin "$(abspath $(SIDE2_BIN))" --sameboy-lib "$(abspath $(SAMEBOY_LIB))" \
		$(if $(filter 1,$(REBUILD_SHIMS)),--rebuild-shims)
	rm -rf build/gen-001
	tar --zstd --no-same-owner -xf build/gen-001.tar.zst -C build
	ln -sfn gen-001/generix-desktop "$(GENERIX_CORE)"

test-world-runtime: build-generix-core
	GENERIX_DIR="$(abspath $(GENERIX_DIR))" $(SBCL) --noinform --no-sysinit --no-userinit --script tests/test-world-runtime.lisp

define stage-generation
	rm -rf $(addprefix $(1)/,$(GENERATION_FILES)) image/$(2)/mkosi.extra/opt/generix
	mkdir -p $(1) image/$(2)/mkosi.extra/opt
	cp -a build/gen-001/. $(1)/
	ln -sfn /var/lib/lilac/generations/desktop/gen-001 image/$(2)/mkosi.extra/opt/generix
endef

check-image-tools:
	@missing=0; \
	for bin in mkosi qemu-system-x86_64; do \
		if command -v $$bin >/dev/null 2>&1; then \
			echo "[OK]      $$bin -> $$(command -v $$bin)"; \
		else \
			echo "[MISSING] $$bin (install on Arch: sudo pacman -S mkosi qemu-base edk2-ovmf)"; \
			missing=1; \
		fi; \
	done; \
	ovmf=""; \
	for f in /usr/share/edk2/x64/OVMF_CODE*.fd /usr/share/OVMF/OVMF_CODE*.fd; do \
		if [ -f "$$f" ]; then ovmf="$$f"; break; fi; \
	done; \
	if [ -n "$$ovmf" ]; then \
		echo "[OK]      OVMF -> $$ovmf"; \
	else \
		echo "[MISSING] OVMF firmware (install on Arch: sudo pacman -S edk2-ovmf)"; \
		missing=1; \
	fi; \
	if python3 -c "import pefile" >/dev/null 2>&1; then \
		echo "[OK]      python-pefile found"; \
	else \
		echo "[MISSING] python-pefile (install on Arch: sudo pacman -S python-pefile)"; \
		missing=1; \
	fi; \
	exit $$missing

build-initrd:
	$(MAKE) -C $(LILAC_INIT) all
	CL_INIT_DIR=$(LILAC_INIT) ./scripts/build-initrd.sh "$(INITRD_IMG)"

stage-minimal: build-bins build-glish build-initrd
	install -Dm755 $(LILAC_INIT)/build/cl-init image/minimal/mkosi.extra/usr/local/bin/cl-init
	install -Dm755 $(LILAC_INIT)/build/lilac-spawn image/minimal/mkosi.extra/usr/local/libexec/lilac-spawn
	install -Dm755 $(AUTH_BIN) image/minimal/mkosi.extra/usr/local/libexec/lilac-auth
	install -Dm755 $(APPROVE_BIN) image/minimal/mkosi.extra/usr/local/libexec/lilac-approve
	install -Dm755 $(LOGD_BIN) image/minimal/mkosi.extra/usr/local/bin/lilac-logd
	install -Dm755 $(HOSTD_BIN) image/minimal/mkosi.extra/usr/local/bin/lilac-hostd
	install -Dm755 $(CTL_BIN) image/minimal/mkosi.extra/usr/local/bin/lilac-ctl
	install -Dm755 $(INSTALL_BIN) image/minimal/mkosi.extra/usr/local/bin/lilac-install
	if [ -x "$(GLISH_DIR)/build/glish" ]; then \
		install -Dm755 "$(GLISH_DIR)/build/glish" image/minimal/mkosi.extra/usr/local/bin/glish; \
		install -Dm755 "$(GLISH_DIR)/build/libglish_spawn.so" image/minimal/mkosi.extra/usr/local/lib/libglish_spawn.so; \
	fi
	ln -sf lilac-ctl image/minimal/mkosi.extra/usr/local/bin/poweroff
	ln -sf lilac-ctl image/minimal/mkosi.extra/usr/local/bin/reboot
	ln -sf lilac-ctl image/minimal/mkosi.extra/usr/local/bin/halt
	ln -sf lilac-ctl image/minimal/mkosi.extra/usr/local/bin/shutdown

image-minimal: check-image-tools stage-minimal
	cd image/minimal && mkosi -f build

image-minimal-fresh: check-image-tools stage-minimal
	cd image/minimal && mkosi -ff build

qemu-serial:
	./scripts/run-qemu-serial.sh

smoke-qemu-serial:
	./scripts/smoke-qemu-serial.sh

smoke-qemu-install:
	./scripts/smoke-qemu-install.sh

.PHONY: smoke-qemu-resume
RESUME_MODULES ?= /usr/lib/modules/$(shell uname -r)
smoke-qemu-resume:
	$(MAKE) -C "$(LILAC_INIT)" all
	CL_INIT_DIR="$(abspath $(LILAC_INIT))" ./scripts/smoke-qemu-resume.sh "$(RESUME_MODULES)"

.PHONY: smoke-qemu-world smoke-qemu-epoch smoke-qemu-host
WORLD_LIVE_IMAGE ?= image/hardware/mkosi.output/lilac-hardware.raw
HERBARIUM_BIN ?=
smoke-qemu-world: build-bins build-generix-core
	$(MAKE) -C "$(LILAC_INIT)" all
	python3 scripts/smoke-qemu-world.py "$(WORLD_LIVE_IMAGE)" --lilac-init "$(LILAC_INIT)" \
		$(if $(HERBARIUM_BIN),--herbarium "$(HERBARIUM_BIN)")

smoke-qemu-host: HERBARIUM_BIN = ../herbarium/build/herbariumd
smoke-qemu-host: build-bins build-splash build-generix-core
	$(MAKE) -C "$(LILAC_INIT)" all
	$(BUILD_BIN) host host-smoke build/host-smoke.tar.zst
	python3 scripts/smoke-qemu-world.py "$(WORLD_LIVE_IMAGE)" --lilac-init "$(LILAC_INIT)" \
		--host-release build/host-smoke.tar.zst --herbarium "$(HERBARIUM_BIN)"

# Isolated two-machine test. The image can supply age or use a local fixture.
AGE_DIR ?=
smoke-qemu-epoch: HERBARIUM_BIN = ../herbarium/build/herbariumd
smoke-qemu-epoch: build-bins build-generix-core
	$(MAKE) -C "$(LILAC_INIT)" all
	python3 scripts/smoke-qemu-world.py "$(WORLD_LIVE_IMAGE)" --lilac-init "$(LILAC_INIT)" \
		--epoch --herbarium "$(HERBARIUM_BIN)" --timeout 620 $(if $(AGE_DIR),--age-dir "$(AGE_DIR)")

stage-desktop: build-bins build-splash build-glish build-cadrlet build-initrd build-generix-core
	install -Dm755 $(LILAC_INIT)/build/cl-init image/desktop/mkosi.extra/usr/local/bin/cl-init
	install -Dm755 $(LILAC_INIT)/build/lilac-spawn image/desktop/mkosi.extra/usr/local/libexec/lilac-spawn
	install -Dm755 $(AUTH_BIN) image/desktop/mkosi.extra/usr/local/libexec/lilac-auth
	install -Dm755 $(APPROVE_BIN) image/desktop/mkosi.extra/usr/local/libexec/lilac-approve
	install -Dm755 $(LOGD_BIN) image/desktop/mkosi.extra/usr/local/bin/lilac-logd
	install -Dm755 $(HOSTD_BIN) image/desktop/mkosi.extra/usr/local/bin/lilac-hostd
	install -Dm755 $(CTL_BIN) image/desktop/mkosi.extra/usr/local/bin/lilac-ctl
	install -Dm755 $(SPLASH_BIN) image/desktop/mkosi.extra/usr/local/bin/lilac-splash
	install -Dm755 $(INSTALL_BIN) image/desktop/mkosi.extra/usr/local/bin/lilac-install
	if [ -x "$(GLISH_DIR)/build/glish" ]; then \
		install -Dm755 "$(GLISH_DIR)/build/glish" image/desktop/mkosi.extra/usr/local/bin/glish; \
		install -Dm755 "$(GLISH_DIR)/build/libglish_spawn.so" image/desktop/mkosi.extra/usr/local/lib/libglish_spawn.so; \
	fi
	if [ -x "$(CADRLET_DIR)/build/cadrlet" ] && [ -f "$(CADRLET_DIR)/build/libcadrlet_tty.so" ]; then \
		install -Dm755 "$(CADRLET_DIR)/build/cadrlet" image/desktop/mkosi.extra/usr/local/bin/cadrlet; \
		install -Dm755 "$(CADRLET_DIR)/build/libcadrlet_tty.so" image/desktop/mkosi.extra/usr/local/lib/cadrlet/libcadrlet_tty.so; \
	fi
	ln -sf lilac-ctl image/desktop/mkosi.extra/usr/local/bin/poweroff
	ln -sf lilac-ctl image/desktop/mkosi.extra/usr/local/bin/reboot
	ln -sf lilac-ctl image/desktop/mkosi.extra/usr/local/bin/halt
	ln -sf lilac-ctl image/desktop/mkosi.extra/usr/local/bin/shutdown
	install -Dm755 $(BUILD_BIN) image/desktop/mkosi.extra/usr/local/bin/lilac-build
	install -Dm644 plugins/lilac-os-bridge/plugin.lisp image/desktop/mkosi.extra/home/lilac/.config/generix/plugins/lilac-os-bridge/plugin.lisp
	$(call stage-generation,$(DESKTOP_GEN),desktop)

image-desktop: check-image-tools stage-desktop
	cd image/desktop && mkosi -f build

image-desktop-fresh: check-image-tools stage-desktop
	cd image/desktop && mkosi -ff build

qemu-desktop:
	./scripts/run-qemu-desktop.sh

smoke-qemu-desktop:
	./scripts/smoke-qemu-desktop.sh

.PHONY: host-generation
HOST_ID ?= host-local
host-generation: build-bins build-splash
	$(BUILD_BIN) host "$(HOST_ID)" "build/$(HOST_ID).tar.zst"

stage-hardware: build-bins build-splash build-glish build-cadrlet build-initrd build-generix-core
	install -Dm755 $(LILAC_INIT)/build/cl-init image/hardware/mkosi.extra/usr/local/bin/cl-init
	install -Dm755 $(LILAC_INIT)/build/lilac-spawn image/hardware/mkosi.extra/usr/local/libexec/lilac-spawn
	install -Dm755 $(AUTH_BIN) image/hardware/mkosi.extra/usr/local/libexec/lilac-auth
	install -Dm755 $(APPROVE_BIN) image/hardware/mkosi.extra/usr/local/libexec/lilac-approve
	install -Dm755 $(LOGD_BIN) image/hardware/mkosi.extra/usr/local/bin/lilac-logd
	install -Dm755 $(HOSTD_BIN) image/hardware/mkosi.extra/usr/local/bin/lilac-hostd
	install -Dm755 $(CTL_BIN) image/hardware/mkosi.extra/usr/local/bin/lilac-ctl
	install -Dm755 $(SPLASH_BIN) image/hardware/mkosi.extra/usr/local/bin/lilac-splash
	install -Dm755 $(INSTALL_BIN) image/hardware/mkosi.extra/usr/local/bin/lilac-install
	install -Dm755 $(BUILD_BIN) image/hardware/mkosi.extra/usr/local/bin/lilac-build
	install -Dm755 scripts/lilac-sync-kernel image/hardware/mkosi.extra/usr/local/bin/lilac-sync-kernel
	install -Dm755 scripts/lilac-pre-upgrade-snapshot image/hardware/mkosi.extra/usr/local/bin/lilac-pre-upgrade-snapshot
	$(BUILD_BIN) host-baseline image/hardware/mkosi.extra
	if [ -f "$(HERBARIUM_CA_CERT)" ]; then \
		install -Dm644 "$(HERBARIUM_CA_CERT)" image/hardware/mkosi.extra/etc/lilac/watson-lan-caddy-ca.crt; \
	fi
	if [ -x "$(GLISH_DIR)/build/glish" ]; then \
		install -Dm755 "$(GLISH_DIR)/build/glish" image/hardware/mkosi.extra/usr/local/bin/glish; \
		install -Dm755 "$(GLISH_DIR)/build/libglish_spawn.so" image/hardware/mkosi.extra/usr/local/lib/libglish_spawn.so; \
	fi
	if [ -x "$(CADRLET_DIR)/build/cadrlet" ] && [ -f "$(CADRLET_DIR)/build/libcadrlet_tty.so" ]; then \
		install -Dm755 "$(CADRLET_DIR)/build/cadrlet" image/hardware/mkosi.extra/usr/local/bin/cadrlet; \
		install -Dm755 "$(CADRLET_DIR)/build/libcadrlet_tty.so" image/hardware/mkosi.extra/usr/local/lib/cadrlet/libcadrlet_tty.so; \
	fi
	ln -sf lilac-ctl image/hardware/mkosi.extra/usr/local/bin/poweroff
	ln -sf lilac-ctl image/hardware/mkosi.extra/usr/local/bin/reboot
	ln -sf lilac-ctl image/hardware/mkosi.extra/usr/local/bin/halt
	ln -sf lilac-ctl image/hardware/mkosi.extra/usr/local/bin/shutdown
	install -Dm644 plugins/lilac-os-bridge/plugin.lisp image/hardware/mkosi.extra/etc/skel/.config/generix/plugins/lilac-os-bridge/plugin.lisp
	rm -rf image/hardware/mkosi.extra/etc/skel/.config/generix/plugins/personal-generix-config \
		image/hardware/mkosi.extra/etc/skel/.config/generix/config.lisp \
		image/hardware/mkosi.extra/usr/local/share/fonts/generix-font
	if [ -f "$(PERSONAL_GENERIX_DIR)/plugin.lisp" ]; then \
		install -Dm644 "$(PERSONAL_GENERIX_DIR)/plugin.lisp" image/hardware/mkosi.extra/etc/skel/.config/generix/plugins/personal-generix-config/plugin.lisp; \
		if [ -f "$(PERSONAL_GENERIX_DIR)/personal-generix-config.asd" ]; then \
			install -Dm644 "$(PERSONAL_GENERIX_DIR)/personal-generix-config.asd" image/hardware/mkosi.extra/etc/skel/.config/generix/plugins/personal-generix-config/personal-generix-config.asd; \
		fi; \
	fi
	if [ -f "$(PERSONAL_GENERIX_CONFIG)" ]; then \
		install -Dm644 "$(PERSONAL_GENERIX_CONFIG)" image/hardware/mkosi.extra/etc/skel/.config/generix/config.lisp; \
	fi
	if [ -d "$(GENERIX_FONT_DIR)/dist/TTF" ]; then \
		mkdir -p image/hardware/mkosi.extra/usr/local/share/fonts/generix-font; \
		cp -a "$(GENERIX_FONT_DIR)/dist/TTF/"*.ttf image/hardware/mkosi.extra/usr/local/share/fonts/generix-font/; \
	fi
	rm -rf image/hardware/mkosi.extra/opt/nyxt \
		image/hardware/mkosi.extra/usr/local/bin/nyxt \
		image/hardware/mkosi.extra/etc/skel/.config/nyxt
	if [ -x "$(NYXT_APPIMAGE)" ]; then \
		tmpdir=$$(mktemp -d); \
		(cd "$$tmpdir" && "$(NYXT_APPIMAGE)" --appimage-extract >/dev/null); \
		mkdir -p image/hardware/mkosi.extra/opt; \
		mv "$$tmpdir/squashfs-root" image/hardware/mkosi.extra/opt/nyxt; \
		chmod -R a+rX image/hardware/mkosi.extra/opt/nyxt; \
		rm -rf "$$tmpdir"; \
		mkdir -p image/hardware/mkosi.extra/usr/local/bin; \
		printf '#!/bin/sh\nexec /opt/nyxt/AppRun "$$@"\n' > image/hardware/mkosi.extra/usr/local/bin/nyxt; \
		chmod 0755 image/hardware/mkosi.extra/usr/local/bin/nyxt; \
	fi
	if [ -d "$(NYXT_CONFIG_DIR)" ]; then \
		for f in config.lisp auto-config.5.lisp generix.lisp; do \
			if [ -f "$(NYXT_CONFIG_DIR)/$$f" ]; then \
				install -Dm644 "$(NYXT_CONFIG_DIR)/$$f" "image/hardware/mkosi.extra/etc/skel/.config/nyxt/$$f"; \
			fi; \
		done; \
	fi
	$(call stage-generation,$(HARDWARE_GEN),hardware)
	if [ -f "$(HARDWARE_GEN)/lib/libsameboy.so" ]; then \
		install -Dm755 "$(HARDWARE_GEN)/lib/libsameboy.so" image/hardware/mkosi.extra/usr/local/lib/libsameboy.so; \
	fi
	if [ -x "$(HARDWARE_GEN)/bin/side2d" ]; then \
		install -Dm755 "$(HARDWARE_GEN)/bin/side2d" image/hardware/mkosi.extra/usr/local/bin/side2d; \
		ln -sf side2d image/hardware/mkosi.extra/usr/local/bin/side2; \
		ln -sf side2d image/hardware/mkosi.extra/usr/local/bin/side2ctl; \
	fi

image-hardware: check-image-tools stage-hardware
	cd image/hardware && mkosi -f build

image-hardware-fresh: check-image-tools stage-hardware
	cd image/hardware && mkosi -ff build

qemu-hardware:
	./scripts/run-qemu-desktop.sh image/hardware/mkosi.output/lilac-hardware.raw

smoke-qemu-hardware:
	./scripts/smoke-qemu-hardware.sh

stage-headless: build-bins build-glish build-initrd
	install -Dm755 $(LILAC_INIT)/build/cl-init image/headless/mkosi.extra/usr/local/bin/cl-init
	install -Dm755 $(LILAC_INIT)/build/lilac-spawn image/headless/mkosi.extra/usr/local/libexec/lilac-spawn
	install -Dm755 $(AUTH_BIN) image/headless/mkosi.extra/usr/local/libexec/lilac-auth
	install -Dm755 $(LOGD_BIN) image/headless/mkosi.extra/usr/local/bin/lilac-logd
	install -Dm755 $(HOSTD_BIN) image/headless/mkosi.extra/usr/local/bin/lilac-hostd
	install -Dm755 $(CTL_BIN) image/headless/mkosi.extra/usr/local/bin/lilac-ctl
	install -Dm755 $(INSTALL_BIN) image/headless/mkosi.extra/usr/local/bin/lilac-install
	install -Dm755 $(BUILD_BIN) image/headless/mkosi.extra/usr/local/bin/lilac-build
	install -Dm755 scripts/lilac-sync-kernel image/headless/mkosi.extra/usr/local/bin/lilac-sync-kernel
	install -Dm755 scripts/lilac-pre-upgrade-snapshot image/headless/mkosi.extra/usr/local/bin/lilac-pre-upgrade-snapshot
	if [ -f "$(HERBARIUM_CA_CERT)" ]; then \
		install -Dm644 "$(HERBARIUM_CA_CERT)" image/headless/mkosi.extra/etc/lilac/watson-lan-caddy-ca.crt; \
	elif [ -f "/etc/lilac/watson-lan-caddy-ca.crt" ]; then \
		install -Dm644 "/etc/lilac/watson-lan-caddy-ca.crt" image/headless/mkosi.extra/etc/lilac/watson-lan-caddy-ca.crt; \
	fi
	if [ -x "$(GLISH_DIR)/build/glish" ]; then \
		install -Dm755 "$(GLISH_DIR)/build/glish" image/headless/mkosi.extra/usr/local/bin/glish; \
		install -Dm755 "$(GLISH_DIR)/build/libglish_spawn.so" image/headless/mkosi.extra/usr/local/lib/libglish_spawn.so; \
	fi
	ln -sf lilac-ctl image/headless/mkosi.extra/usr/local/bin/poweroff
	ln -sf lilac-ctl image/headless/mkosi.extra/usr/local/bin/reboot
	ln -sf lilac-ctl image/headless/mkosi.extra/usr/local/bin/halt
	ln -sf lilac-ctl image/headless/mkosi.extra/usr/local/bin/shutdown

image-headless: check-image-tools stage-headless
	cd image/headless && mkosi -f build

image-headless-fresh: check-image-tools stage-headless
	cd image/headless && mkosi -ff build

qemu-headless:
	./scripts/run-qemu-serial.sh image/headless/mkosi.output/lilac-headless.raw

smoke-qemu-headless:
	./scripts/smoke-qemu-headless.sh

smoke-qemu-headless-update:
	./scripts/smoke-qemu-headless-update.sh

image: check-image-tools
	cd image && mkosi build

boot-qemu: check-image-tools
	cd image && mkosi qemu

clean:
	rm -rf build \
		image/mkosi.output image/mkosi.cache image/mkosi.builddir \
		image/minimal/mkosi.output image/minimal/mkosi.cache image/minimal/mkosi.builddir \
		image/minimal/mkosi.extra/usr/local/bin/cl-init \
		image/minimal/mkosi.extra/usr/local/bin/lilac-logd \
		image/minimal/mkosi.extra/usr/local/bin/lilac-hostd \
		image/minimal/mkosi.extra/usr/local/bin/lilac-ctl \
		image/minimal/mkosi.extra/usr/local/bin/lilac-install \
		image/minimal/mkosi.extra/usr/local/bin/glish \
		image/minimal/mkosi.extra/usr/local/lib/libglish_spawn.so \
		image/minimal/mkosi.extra/usr/local/bin/poweroff \
		image/minimal/mkosi.extra/usr/local/bin/reboot \
		image/minimal/mkosi.extra/usr/local/bin/halt \
		image/minimal/mkosi.extra/usr/local/bin/shutdown \
		image/minimal/mkosi.extra/usr/local/libexec/lilac-spawn \
		image/minimal/mkosi.extra/usr/local/libexec/lilac-auth \
		image/minimal/mkosi.extra/usr/local/libexec/lilac-approve \
		image/desktop/mkosi.output image/desktop/mkosi.cache image/desktop/mkosi.builddir \
		image/desktop/mkosi.extra/usr/local/bin/cl-init \
		image/desktop/mkosi.extra/usr/local/bin/lilac-logd \
		image/desktop/mkosi.extra/usr/local/bin/lilac-hostd \
		image/desktop/mkosi.extra/usr/local/bin/lilac-ctl \
		image/desktop/mkosi.extra/usr/local/bin/lilac-splash \
		image/desktop/mkosi.extra/usr/local/bin/lilac-install \
		image/desktop/mkosi.extra/usr/local/bin/glish \
		image/desktop/mkosi.extra/usr/local/lib/libglish_spawn.so \
		image/desktop/mkosi.extra/usr/local/bin/cadrlet \
		image/desktop/mkosi.extra/usr/local/lib/cadrlet \
		image/desktop/mkosi.extra/usr/local/bin/poweroff \
		image/desktop/mkosi.extra/usr/local/bin/reboot \
		image/desktop/mkosi.extra/usr/local/bin/halt \
		image/desktop/mkosi.extra/usr/local/bin/shutdown \
		image/desktop/mkosi.extra/usr/local/libexec/lilac-spawn \
		image/desktop/mkosi.extra/usr/local/libexec/lilac-auth \
		image/desktop/mkosi.extra/usr/local/libexec/lilac-approve \
		image/desktop/mkosi.extra/usr/local/bin/lilac-build \
		$(addprefix $(DESKTOP_GEN)/,$(GENERATION_FILES)) \
		image/desktop/mkosi.extra/home/lilac/.config/generix/plugins/lilac-os-bridge/plugin.lisp \
		image/desktop/mkosi.extra/opt/generix \
		image/hardware/mkosi.output image/hardware/mkosi.cache image/hardware/mkosi.builddir \
		image/hardware/mkosi.extra/usr/local/bin/cl-init \
		image/hardware/mkosi.extra/usr/local/bin/lilac-logd \
		image/hardware/mkosi.extra/usr/local/bin/lilac-hostd \
		image/hardware/mkosi.extra/usr/local/bin/lilac-ctl \
		image/hardware/mkosi.extra/usr/local/bin/lilac-splash \
		image/hardware/mkosi.extra/usr/local/bin/lilac-install \
		image/hardware/mkosi.extra/usr/local/bin/lilac-build \
		image/hardware/mkosi.extra/usr/local/bin/lilac-sync-kernel \
		image/hardware/mkosi.extra/usr/local/bin/lilac-pre-upgrade-snapshot \
		image/hardware/mkosi.extra/usr/local/share/lilac/stock \
		image/hardware/mkosi.extra/etc/lilac/watson-lan-caddy-ca.crt \
		image/hardware/mkosi.extra/usr/local/bin/glish \
		image/hardware/mkosi.extra/usr/local/lib/libglish_spawn.so \
		image/hardware/mkosi.extra/usr/local/bin/cadrlet \
		image/hardware/mkosi.extra/usr/local/lib/cadrlet \
		image/hardware/mkosi.extra/usr/local/bin/side2d \
		image/hardware/mkosi.extra/usr/local/bin/side2 \
		image/hardware/mkosi.extra/usr/local/bin/side2ctl \
		image/hardware/mkosi.extra/usr/local/lib/libsameboy.so \
		image/hardware/mkosi.extra/usr/local/bin/poweroff \
		image/hardware/mkosi.extra/usr/local/bin/reboot \
		image/hardware/mkosi.extra/usr/local/bin/halt \
		image/hardware/mkosi.extra/usr/local/bin/shutdown \
		image/hardware/mkosi.extra/usr/local/libexec/lilac-spawn \
		image/hardware/mkosi.extra/usr/local/libexec/lilac-auth \
		image/hardware/mkosi.extra/usr/local/libexec/lilac-approve \
		$(addprefix $(HARDWARE_GEN)/,$(GENERATION_FILES)) \
		image/hardware/mkosi.extra/etc/skel/.config/generix/plugins/lilac-os-bridge/plugin.lisp \
		image/hardware/mkosi.extra/etc/skel/.config/generix/plugins/personal-generix-config \
		image/hardware/mkosi.extra/etc/skel/.config/generix/config.lisp \
		image/hardware/mkosi.extra/etc/skel/.config/nyxt \
		image/hardware/mkosi.extra/usr/local/share/fonts/generix-font \
		image/hardware/mkosi.extra/opt/nyxt \
		image/hardware/mkosi.extra/usr/local/bin/nyxt \
		image/hardware/mkosi.extra/opt/generix \
		image/headless/mkosi.output image/headless/mkosi.cache image/headless/mkosi.builddir \
		image/headless/mkosi.extra/usr/local/bin/cl-init \
		image/headless/mkosi.extra/usr/local/bin/lilac-logd \
		image/headless/mkosi.extra/usr/local/bin/lilac-hostd \
		image/headless/mkosi.extra/usr/local/bin/lilac-ctl \
		image/headless/mkosi.extra/usr/local/bin/lilac-install \
		image/headless/mkosi.extra/usr/local/bin/lilac-build \
		image/headless/mkosi.extra/usr/local/bin/lilac-sync-kernel \
		image/headless/mkosi.extra/usr/local/bin/lilac-pre-upgrade-snapshot \
		image/headless/mkosi.extra/etc/lilac/watson-lan-caddy-ca.crt \
		image/headless/mkosi.extra/usr/local/bin/glish \
		image/headless/mkosi.extra/usr/local/lib/libglish_spawn.so \
		image/headless/mkosi.extra/usr/local/bin/poweroff \
		image/headless/mkosi.extra/usr/local/bin/reboot \
		image/headless/mkosi.extra/usr/local/bin/halt \
		image/headless/mkosi.extra/usr/local/bin/shutdown \
		image/headless/mkosi.extra/usr/local/libexec/lilac-spawn \
		image/headless/mkosi.extra/usr/local/libexec/lilac-auth \
		image/headless/mkosi.extra/usr/local/share/lilac/stock
