# Agent Instructions (`cl-LILAC/lilac-os`)

`lilac-os` provides the Common Lisp OS userspace layer (`lilac-hostd`, `lilac-ctl`, `lilac-build`, `lilac-install`, `lilac-logd`, `lilac-splash`, auth helpers, hooks, services/policy), `mkosi` image profiles, QEMU harnesses, and the `scripts/lilac-release` coordinated release orchestrator.

## Engineering Rules

1. **Work in a dedicated git worktree** on a feature branch; never edit directly on `main`.
2. **Clean boundaries:** keep host tools, Epoch approval (`docs/epoch.md`), host release payloads (`docs/host-releases.md`), and package boundaries (`docs/PACKAGES_RFC.md`) clean and auditable. Record settled architectural decisions in `docs/design-log.md`.
3. **Host payload invariants:** respect the receiver-owned stock file list and baseline checks (`docs/host-releases.md` — 14 files on `x86_64`, 10 files on `aarch64` for v1). Never silently change the fixed v1 payload layout without following the documented v1→v2 bridge migration.
4. **Never commit personal configs, keys, tokens, or machine-specific secrets.**

## Generix Handbook (Required on Every Change)

Whenever you add, modify, refactor, or remove user-visible behavior, apps, commands, settings, keybindings, Lisp APIs, wire protocols, or host/OS tools:

1. Check drift in the sibling [`cl-LILAC/generix-handbook`](https://github.com/cl-LILAC/generix-handbook) checkout (`make drift`, `make drift-os`, `make drift-repo REPO=<repo>`, or `bin/lilac-handbook which ...`).
2. Update, add, refactor, or remove the affected chapters under `generix-handbook/pages/` (plus `covers`, typed refs, `command-lines.sexp`, and `INVESTIGATIONS.md` when applicable) following `generix-handbook/CONTRIBUTING.md`.
3. Verify with `make test lint` and `make check` (plus the relevant volume/integration tests). Only advance a chapter's `verified` commit after running its checks against that revision.

Use `make drift-os` in `../generix-handbook` to catch affected chapters under `pages/system/`.

## Post-Merge Herbarium Release Train (Required)

Whenever you add, modify, refactor, or remove host tools or OS payload components (`lilac-hostd`, `lilac-ctl`, `lilac-build`, `lilac-install`, `lilac-logd`, `lilac-splash`, auth helpers, kernel-sync/pre-upgrade hooks, `services.lisp`, `policy.sexp`, or release/packaging runtime):

1. Ensure unit tests, QEMU smoke tests (`make smoke-qemu-host` / relevant targets), and Handbook drift checks pass before merging to `main`.
2. **Feature agents do NOT spawn competing `scripts/lilac-release` builds per PR.** After merging cleanly to `main`, stage your commit into Herbarium's open release accumulator batch via **`herbarium_train_stage`** (`slot: "host"` and/or `"desktop"`, `repo: "lilac-os"`, `commit`, `summary`, `handbook_commit`, `requires_host_p: true`).
3. **One serialized Release Builder claims and cuts the accumulated batch** via **`herbarium_train_claim`** (which locks the slot and mints the authoritative next `host-NNN` / `gen-NNN`), then prepares the release workspace using `scripts/lilac-release`:
   - `init` (pin clean commits for `lilac-os`, `generix`, `cl-side2`, `generix-handbook`, and `side2d`)
   - `build` (`x86_64` and `aarch64`)
   - `audit` (`--arch all`)
   - `verify-workers` (`--arch all`)
   - VM rehearsal (`make smoke-qemu-host` / `rehearse-arm64`)
   - `fixture` (offline round-trip)
   - `preflight` (read-only registry check)
   - mark ready via **`herbarium_train_ready`** (protecting candidate artifacts from GC)
4. **Stop before publishing** and ask the operator for explicit confirmation before running `scripts/lilac-release publish ... --confirm-publish` and `herbarium_train_complete`. Always preserve existing channel defaults (`--no-latest`) and never touch physical target machines unasked.
