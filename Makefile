SBCL         ?= sbcl
LILAC_INIT   ?= ../lilac-init

.PHONY: test check-image-tools stage-minimal image-minimal image-minimal-fresh qemu-serial smoke-qemu-serial image boot-qemu clean

test:
	$(SBCL) --noinform --non-interactive --load tests/run-tests.lisp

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

stage-minimal:
	$(MAKE) -C $(LILAC_INIT) all
	install -Dm755 $(LILAC_INIT)/build/cl-init image/minimal/mkosi.extra/usr/local/bin/cl-init
	install -Dm755 $(LILAC_INIT)/build/lilac-spawn image/minimal/mkosi.extra/usr/local/libexec/lilac-spawn

image-minimal: check-image-tools stage-minimal
	cd image/minimal && mkosi -f build

image-minimal-fresh: check-image-tools stage-minimal
	cd image/minimal && mkosi -ff build

qemu-serial:
	./scripts/run-qemu-serial.sh

smoke-qemu-serial:
	./scripts/smoke-qemu-serial.sh

image: check-image-tools
	cd image && mkosi build

boot-qemu: check-image-tools
	cd image && mkosi qemu

clean:
	rm -rf build \
		image/mkosi.output image/mkosi.cache image/mkosi.builddir \
		image/minimal/mkosi.output image/minimal/mkosi.cache image/minimal/mkosi.builddir \
		image/minimal/mkosi.extra/usr/local/bin/cl-init \
		image/minimal/mkosi.extra/usr/local/libexec/lilac-spawn
