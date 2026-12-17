SBCL         ?= sbcl
CC           ?= cc
SBCL_HEAP_MB ?= 256
LILAC_INIT   ?= ../lilac-init
GENERIX_DIR  ?= ../generix
GENERIX_FONT_DIR ?= ../generix-font
GLISH_DIR    ?= ../glish
SIDE2_BIN    ?= $(HOME)/Repos/side2/dist/side2d
SAMEBOY_LIB  ?= $(HOME)/Repos/SameBoy/build/lib/libsameboy.so
PERSONAL_GENERIX_DIR    ?= $(HOME)/Repos/personal-generix-config
PERSONAL_GENERIX_CONFIG ?= $(HOME)/.config/generix/config.lisp
NYXT_VERSION            ?= 5.2.0
NYXT_APPIMAGE           ?= $(HOME)/Downloads/Nyxt-$(NYXT_VERSION)-x86_64.AppImage
NYXT_CONFIG_DIR         ?= $(HOME)/.config/nyxt
HERBARIUM_CA_CERT       ?= $(HOME)/.config/lilac/watson-lan-caddy-ca.crt
AUTH_BIN     := build/lilac-auth
LOGD_BIN     := build/lilac-logd
HOSTD_BIN    := build/lilac-hostd
CTL_BIN      := build/lilac-ctl
INSTALL_BIN  := build/lilac-install
BUILD_BIN    := build/lilac-build
GENERIX_CORE := build/generix-desktop
INITRD_IMG   := build/lilac-initrd.cpio.zst

.PHONY: test build-auth build-logd build-hostd build-ctl build-install build-builder build-glish build-generix-core build-bins build-initrd check-image-tools stage-minimal image-minimal image-minimal-fresh qemu-serial smoke-qemu-serial smoke-qemu-install stage-desktop image-desktop image-desktop-fresh qemu-desktop smoke-qemu-desktop stage-hardware image-hardware image-hardware-fresh qemu-hardware smoke-qemu-hardware image boot-qemu clean

test: build-auth
	$(SBCL) --noinform --non-interactive --load tests/run-tests.lisp
	$(SBCL) --noinform --non-interactive --eval '(require :asdf)' --eval '(asdf:load-asd (truename "cl-lblm.asd"))' --eval '(asdf:load-system "cl-lblm")' --load tests/test-power-audio.lisp
	$(SBCL) --noinform --non-interactive --eval '(require :asdf)' --eval '(asdf:load-asd (truename "cl-lblm.asd"))' --eval '(asdf:load-system "cl-lblm")' --load tests/test-guests.lisp
	$(SBCL) --noinform --non-interactive --eval '(require :asdf)' --eval '(asdf:load-asd (truename "cl-lblm.asd"))' --eval '(asdf:load-system "cl-lblm")' --load tests/test-auth-policy.lisp
	$(SBCL) --noinform --non-interactive --eval '(require :asdf)' --eval '(asdf:load-asd (truename "cl-lblm.asd"))' --eval '(asdf:load-system "cl-lblm")' --load tests/test-session.lisp
	$(SBCL) --noinform --non-interactive --eval '(require :asdf)' --eval '(asdf:load-asd (truename "cl-lblm.asd"))' --eval '(asdf:load-system "cl-lblm")' --load tests/test-build.lisp
	$(SBCL) --noinform --non-interactive --eval '(require :asdf)' --eval '(asdf:load-asd (truename "cl-lblm.asd"))' --eval '(asdf:load-system "cl-lblm")' --load tests/test-registry.lisp
	$(SBCL) --noinform --non-interactive --eval '(require :asdf)' --eval '(asdf:load-asd (truename "cl-lblm.asd"))' --eval '(asdf:load-system "cl-lblm")' --load tests/test-registry-cli.lisp
	$(SBCL) --noinform --non-interactive --load tests/test-generix-bridge.lisp
	./tests/test-sync-kernel.sh
	./tests/test-pre-upgrade-snapshot.sh

build-auth:
	mkdir -p build
	$(CC) -std=c11 -O2 -Wall -Wextra -Werror -D_GNU_SOURCE c/lilac_auth.c -lpam -o $(AUTH_BIN)

build-logd:
	mkdir -p build
	$(SBCL) --dynamic-space-size $(SBCL_HEAP_MB) --noinform --non-interactive \
		--eval '(require :asdf)' \
		--eval '(require :sb-posix)' \
		--eval '(require :sb-bsd-sockets)' \
		--eval '(asdf:load-asd (merge-pathnames "cl-lblm.asd" (truename ".")))' \
		--eval '(asdf:load-system "cl-lblm")' \
		--eval '(sb-ext:save-lisp-and-die "$(LOGD_BIN).tmp" :toplevel (function cl-lblm:lilac-logd-cli-main) :executable t :save-runtime-options t :compression (if (member :sb-core-compression *features*) t nil))'
	mv -f "$(LOGD_BIN).tmp" "$(LOGD_BIN)"

build-hostd:
	mkdir -p build
	$(SBCL) --dynamic-space-size $(SBCL_HEAP_MB) --noinform --non-interactive \
		--eval '(require :asdf)' \
		--eval '(require :sb-posix)' \
		--eval '(require :sb-bsd-sockets)' \
		--eval '(asdf:load-asd (merge-pathnames "cl-lblm.asd" (truename ".")))' \
		--eval '(asdf:load-system "cl-lblm")' \
		--eval '(sb-ext:save-lisp-and-die "$(HOSTD_BIN).tmp" :toplevel (function cl-lblm:lilac-hostd-cli-main) :executable t :save-runtime-options t :compression (if (member :sb-core-compression *features*) t nil))'
	mv -f "$(HOSTD_BIN).tmp" "$(HOSTD_BIN)"

build-ctl:
	mkdir -p build
	$(SBCL) --dynamic-space-size $(SBCL_HEAP_MB) --noinform --non-interactive \
		--eval '(require :asdf)' \
		--eval '(require :sb-posix)' \
		--eval '(require :sb-bsd-sockets)' \
		--eval '(asdf:load-asd (merge-pathnames "cl-lblm.asd" (truename ".")))' \
		--eval '(asdf:load-system "cl-lblm")' \
		--eval '(sb-ext:save-lisp-and-die "$(CTL_BIN).tmp" :toplevel (function cl-lblm:lilac-ctl-cli-main) :executable t :save-runtime-options t :compression (if (member :sb-core-compression *features*) t nil))'
	mv -f "$(CTL_BIN).tmp" "$(CTL_BIN)"

build-install:
	mkdir -p build
	$(SBCL) --dynamic-space-size $(SBCL_HEAP_MB) --noinform --non-interactive \
		--eval '(require :asdf)' \
		--eval '(require :sb-posix)' \
		--eval '(require :sb-bsd-sockets)' \
		--eval '(asdf:load-asd (merge-pathnames "cl-lblm.asd" (truename ".")))' \
		--eval '(asdf:load-system "cl-lblm")' \
		--eval '(sb-ext:save-lisp-and-die "$(INSTALL_BIN).tmp" :toplevel (function cl-lblm:lilac-install-cli-main) :executable t :save-runtime-options t :compression (if (member :sb-core-compression *features*) t nil))'
	mv -f "$(INSTALL_BIN).tmp" "$(INSTALL_BIN)"

build-builder:
	mkdir -p build
	$(SBCL) --dynamic-space-size $(SBCL_HEAP_MB) --noinform --non-interactive \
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

build-generix-core:
	mkdir -p build
	GENERIX_DIR="$(GENERIX_DIR)" GENERIX_CORE_OUT="$(GENERIX_CORE).tmp" \
		$(SBCL) --dynamic-space-size 512 --noinform --non-interactive \
		--load scripts/build-generix-core.lisp
	mv -f "$(GENERIX_CORE).tmp" "$(GENERIX_CORE)"

.PHONY: smoke-generix-worker
smoke-generix-worker: build-generix-core
	mkdir -p build/worker-smoke/lisp
	cp "$(GENERIX_CORE)" build/worker-smoke/generix-desktop
	cp "$(GENERIX_DIR)/lisp/worker.lisp" build/worker-smoke/lisp/
	scripts/smoke-generix-worker.sh build/worker-smoke/generix-desktop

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

stage-desktop: build-bins build-glish build-initrd build-generix-core
	install -Dm755 $(LILAC_INIT)/build/cl-init image/desktop/mkosi.extra/usr/local/bin/cl-init
	install -Dm755 $(LILAC_INIT)/build/lilac-spawn image/desktop/mkosi.extra/usr/local/libexec/lilac-spawn
	install -Dm755 $(AUTH_BIN) image/desktop/mkosi.extra/usr/local/libexec/lilac-auth
	install -Dm755 $(LOGD_BIN) image/desktop/mkosi.extra/usr/local/bin/lilac-logd
	install -Dm755 $(HOSTD_BIN) image/desktop/mkosi.extra/usr/local/bin/lilac-hostd
	install -Dm755 $(CTL_BIN) image/desktop/mkosi.extra/usr/local/bin/lilac-ctl
	install -Dm755 $(INSTALL_BIN) image/desktop/mkosi.extra/usr/local/bin/lilac-install
	if [ -x "$(GLISH_DIR)/build/glish" ]; then \
		install -Dm755 "$(GLISH_DIR)/build/glish" image/desktop/mkosi.extra/usr/local/bin/glish; \
		install -Dm755 "$(GLISH_DIR)/build/libglish_spawn.so" image/desktop/mkosi.extra/usr/local/lib/libglish_spawn.so; \
	fi
	ln -sf lilac-ctl image/desktop/mkosi.extra/usr/local/bin/poweroff
	ln -sf lilac-ctl image/desktop/mkosi.extra/usr/local/bin/reboot
	ln -sf lilac-ctl image/desktop/mkosi.extra/usr/local/bin/halt
	ln -sf lilac-ctl image/desktop/mkosi.extra/usr/local/bin/shutdown
	install -Dm755 $(GENERIX_CORE) image/desktop/mkosi.extra/var/lib/lilac/generations/desktop/gen-001/generix-desktop
	install -Dm644 plugins/lilac-os-bridge/plugin.lisp image/desktop/mkosi.extra/home/lilac/.config/generix/plugins/lilac-os-bridge/plugin.lisp
	rm -rf image/desktop/mkosi.extra/opt/generix
	mkdir -p image/desktop/mkosi.extra/opt/generix/build image/desktop/mkosi.extra/opt/generix/scripts
	cp -a $(GENERIX_DIR)/generix.asd $(GENERIX_DIR)/lisp $(GENERIX_DIR)/apps $(GENERIX_DIR)/assets image/desktop/mkosi.extra/opt/generix/
	cp -a $(GENERIX_DIR)/scripts/run-standalone.lisp image/desktop/mkosi.extra/opt/generix/scripts/
	if [ -f "$(GENERIX_DIR)/Makefile" ]; then \
		$(MAKE) -C "$(GENERIX_DIR)" -j1 side2; \
	fi
	install -Dm755 $(GENERIX_DIR)/build/libhal_wlroots.so image/desktop/mkosi.extra/opt/generix/build/libhal_wlroots.so
	for so in libgenerix_font.so libgenerix_pty.so libgenerix_term.so libgenerix_ts.so libgenerix_side2.so libgenerix_gamepad.so libgenerix_gbc.so; do \
		if [ -f "$(GENERIX_DIR)/build/$$so" ]; then \
			install -Dm755 "$(GENERIX_DIR)/build/$$so" "image/desktop/mkosi.extra/opt/generix/build/$$so"; \
		fi; \
	done
	if [ -d "$(GENERIX_DIR)/build/bootroms" ]; then \
		cp -a "$(GENERIX_DIR)/build/bootroms" image/desktop/mkosi.extra/opt/generix/build/; \
	fi

image-desktop: check-image-tools stage-desktop
	cd image/desktop && mkosi -f build

image-desktop-fresh: check-image-tools stage-desktop
	cd image/desktop && mkosi -ff build

qemu-desktop:
	./scripts/run-qemu-desktop.sh

smoke-qemu-desktop:
	./scripts/smoke-qemu-desktop.sh

stage-hardware: build-bins build-glish build-initrd build-generix-core
	install -Dm755 $(LILAC_INIT)/build/cl-init image/hardware/mkosi.extra/usr/local/bin/cl-init
	install -Dm755 $(LILAC_INIT)/build/lilac-spawn image/hardware/mkosi.extra/usr/local/libexec/lilac-spawn
	install -Dm755 $(AUTH_BIN) image/hardware/mkosi.extra/usr/local/libexec/lilac-auth
	install -Dm755 $(LOGD_BIN) image/hardware/mkosi.extra/usr/local/bin/lilac-logd
	install -Dm755 $(HOSTD_BIN) image/hardware/mkosi.extra/usr/local/bin/lilac-hostd
	install -Dm755 $(CTL_BIN) image/hardware/mkosi.extra/usr/local/bin/lilac-ctl
	install -Dm755 $(INSTALL_BIN) image/hardware/mkosi.extra/usr/local/bin/lilac-install
	install -Dm755 $(BUILD_BIN) image/hardware/mkosi.extra/usr/local/bin/lilac-build
	install -Dm755 scripts/lilac-sync-kernel image/hardware/mkosi.extra/usr/local/bin/lilac-sync-kernel
	install -Dm755 scripts/lilac-pre-upgrade-snapshot image/hardware/mkosi.extra/usr/local/bin/lilac-pre-upgrade-snapshot
	if [ -f "$(HERBARIUM_CA_CERT)" ]; then \
		install -Dm644 "$(HERBARIUM_CA_CERT)" image/hardware/mkosi.extra/etc/lilac/watson-lan-caddy-ca.crt; \
	fi
	if [ -x "$(GLISH_DIR)/build/glish" ]; then \
		install -Dm755 "$(GLISH_DIR)/build/glish" image/hardware/mkosi.extra/usr/local/bin/glish; \
		install -Dm755 "$(GLISH_DIR)/build/libglish_spawn.so" image/hardware/mkosi.extra/usr/local/lib/libglish_spawn.so; \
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
	rm -rf image/hardware/mkosi.extra/var/lib/lilac/generations/desktop/gen-001/build \
		image/hardware/mkosi.extra/var/lib/lilac/generations/desktop/gen-001/lisp \
		image/hardware/mkosi.extra/var/lib/lilac/generations/desktop/gen-001/apps \
		image/hardware/mkosi.extra/var/lib/lilac/generations/desktop/gen-001/assets \
		image/hardware/mkosi.extra/var/lib/lilac/generations/desktop/gen-001/scripts \
		image/hardware/mkosi.extra/var/lib/lilac/generations/desktop/gen-001/lib \
		image/hardware/mkosi.extra/var/lib/lilac/generations/desktop/gen-001/bin \
		image/hardware/mkosi.extra/opt/generix
	mkdir -p image/hardware/mkosi.extra/var/lib/lilac/generations/desktop/gen-001/build \
		image/hardware/mkosi.extra/var/lib/lilac/generations/desktop/gen-001/scripts \
		image/hardware/mkosi.extra/opt
	install -Dm755 $(GENERIX_CORE) image/hardware/mkosi.extra/var/lib/lilac/generations/desktop/gen-001/generix-desktop
	cp -a $(GENERIX_DIR)/generix.asd $(GENERIX_DIR)/lisp $(GENERIX_DIR)/apps $(GENERIX_DIR)/assets image/hardware/mkosi.extra/var/lib/lilac/generations/desktop/gen-001/
	cp -a $(GENERIX_DIR)/scripts/run-standalone.lisp image/hardware/mkosi.extra/var/lib/lilac/generations/desktop/gen-001/scripts/
	if [ -f "$(GENERIX_DIR)/Makefile" ]; then \
		$(MAKE) -C "$(GENERIX_DIR)" -j1 side2; \
	fi
	install -Dm755 $(GENERIX_DIR)/build/libhal_wlroots.so image/hardware/mkosi.extra/var/lib/lilac/generations/desktop/gen-001/build/libhal_wlroots.so
	for so in libgenerix_font.so libgenerix_pty.so libgenerix_term.so libgenerix_ts.so libgenerix_side2.so libgenerix_gamepad.so libgenerix_gbc.so; do \
		if [ -f "$(GENERIX_DIR)/build/$$so" ]; then \
			install -Dm755 "$(GENERIX_DIR)/build/$$so" "image/hardware/mkosi.extra/var/lib/lilac/generations/desktop/gen-001/build/$$so"; \
		fi; \
	done
	if [ -d "$(GENERIX_DIR)/build/bootroms" ]; then \
		cp -a "$(GENERIX_DIR)/build/bootroms" image/hardware/mkosi.extra/var/lib/lilac/generations/desktop/gen-001/build/; \
	fi
	if [ -f "$(SAMEBOY_LIB)" ]; then \
		install -Dm755 "$(SAMEBOY_LIB)" image/hardware/mkosi.extra/var/lib/lilac/generations/desktop/gen-001/lib/libsameboy.so; \
		install -Dm755 "$(SAMEBOY_LIB)" image/hardware/mkosi.extra/usr/local/lib/libsameboy.so; \
	fi
	if [ -x "$(SIDE2_BIN)" ]; then \
		install -Dm755 "$(SIDE2_BIN)" image/hardware/mkosi.extra/var/lib/lilac/generations/desktop/gen-001/bin/side2d; \
		ln -sf side2d image/hardware/mkosi.extra/var/lib/lilac/generations/desktop/gen-001/bin/side2; \
		ln -sf side2d image/hardware/mkosi.extra/var/lib/lilac/generations/desktop/gen-001/bin/side2ctl; \
		install -Dm755 "$(SIDE2_BIN)" image/hardware/mkosi.extra/usr/local/bin/side2d; \
		ln -sf side2d image/hardware/mkosi.extra/usr/local/bin/side2; \
		ln -sf side2d image/hardware/mkosi.extra/usr/local/bin/side2ctl; \
	fi
	ln -sfn /var/lib/lilac/generations/desktop/gen-001 image/hardware/mkosi.extra/opt/generix

image-hardware: check-image-tools stage-hardware
	cd image/hardware && mkosi -f build

image-hardware-fresh: check-image-tools stage-hardware
	cd image/hardware && mkosi -ff build

qemu-hardware:
	./scripts/run-qemu-desktop.sh image/hardware/mkosi.output/lilac-hardware.raw

smoke-qemu-hardware:
	./scripts/smoke-qemu-hardware.sh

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
		image/desktop/mkosi.output image/desktop/mkosi.cache image/desktop/mkosi.builddir \
		image/desktop/mkosi.extra/usr/local/bin/cl-init \
		image/desktop/mkosi.extra/usr/local/bin/lilac-logd \
		image/desktop/mkosi.extra/usr/local/bin/lilac-hostd \
		image/desktop/mkosi.extra/usr/local/bin/lilac-ctl \
		image/desktop/mkosi.extra/usr/local/bin/lilac-install \
		image/desktop/mkosi.extra/usr/local/bin/glish \
		image/desktop/mkosi.extra/usr/local/lib/libglish_spawn.so \
		image/desktop/mkosi.extra/usr/local/bin/poweroff \
		image/desktop/mkosi.extra/usr/local/bin/reboot \
		image/desktop/mkosi.extra/usr/local/bin/halt \
		image/desktop/mkosi.extra/usr/local/bin/shutdown \
		image/desktop/mkosi.extra/usr/local/libexec/lilac-spawn \
		image/desktop/mkosi.extra/usr/local/libexec/lilac-auth \
		image/desktop/mkosi.extra/var/lib/lilac/generations/desktop/gen-001/generix-desktop \
		image/desktop/mkosi.extra/home/lilac/.config/generix/plugins/lilac-os-bridge/plugin.lisp \
		image/desktop/mkosi.extra/opt/generix \
		image/hardware/mkosi.output image/hardware/mkosi.cache image/hardware/mkosi.builddir \
		image/hardware/mkosi.extra/usr/local/bin/cl-init \
		image/hardware/mkosi.extra/usr/local/bin/lilac-logd \
		image/hardware/mkosi.extra/usr/local/bin/lilac-hostd \
		image/hardware/mkosi.extra/usr/local/bin/lilac-ctl \
		image/hardware/mkosi.extra/usr/local/bin/lilac-install \
		image/hardware/mkosi.extra/usr/local/bin/lilac-build \
		image/hardware/mkosi.extra/usr/local/bin/lilac-sync-kernel \
		image/hardware/mkosi.extra/usr/local/bin/lilac-pre-upgrade-snapshot \
		image/hardware/mkosi.extra/etc/lilac/watson-lan-caddy-ca.crt \
		image/hardware/mkosi.extra/usr/local/bin/glish \
		image/hardware/mkosi.extra/usr/local/lib/libglish_spawn.so \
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
		image/hardware/mkosi.extra/var/lib/lilac/generations/desktop/gen-001/generix-desktop \
		image/hardware/mkosi.extra/var/lib/lilac/generations/desktop/gen-001/generix.asd \
		image/hardware/mkosi.extra/var/lib/lilac/generations/desktop/gen-001/lisp \
		image/hardware/mkosi.extra/var/lib/lilac/generations/desktop/gen-001/apps \
		image/hardware/mkosi.extra/var/lib/lilac/generations/desktop/gen-001/assets \
		image/hardware/mkosi.extra/var/lib/lilac/generations/desktop/gen-001/scripts \
		image/hardware/mkosi.extra/var/lib/lilac/generations/desktop/gen-001/build \
		image/hardware/mkosi.extra/var/lib/lilac/generations/desktop/gen-001/lib \
		image/hardware/mkosi.extra/var/lib/lilac/generations/desktop/gen-001/bin \
		image/hardware/mkosi.extra/etc/skel/.config/generix/plugins/lilac-os-bridge/plugin.lisp \
		image/hardware/mkosi.extra/etc/skel/.config/generix/plugins/personal-generix-config \
		image/hardware/mkosi.extra/etc/skel/.config/generix/config.lisp \
		image/hardware/mkosi.extra/etc/skel/.config/nyxt \
		image/hardware/mkosi.extra/usr/local/share/fonts/generix-font \
		image/hardware/mkosi.extra/opt/nyxt \
		image/hardware/mkosi.extra/usr/local/bin/nyxt \
		image/hardware/mkosi.extra/opt/generix
