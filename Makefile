SBCL ?= sbcl

.PHONY: test check-image-tools image boot-qemu clean

test:
	$(SBCL) --noinform --non-interactive --load tests/run-tests.lisp

check-image-tools:
	@for bin in mkosi qemu-system-x86_64; do \
		if command -v $$bin >/dev/null 2>&1; then \
			echo "[OK]      $$bin -> $$(command -v $$bin)"; \
		else \
			echo "[MISSING] $$bin (install on Arch: sudo pacman -S mkosi qemu-desktop edk2-ovmf)"; \
		fi; \
	done

image: check-image-tools
	cd image && mkosi build

boot-qemu: check-image-tools
	cd image && mkosi qemu

clean:
	rm -rf build image/mkosi.output image/mkosi.cache image/mkosi.builddir
