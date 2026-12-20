# RFC: Tier 2 Live Generix Packages on Herbarium

**Status:** Approved & implementing (2026-12-20)  
**Scope:** `lilac-os`, `generix`, and `herbarium`  
**Decisions:**
- **Herbarium index compatibility:** **Option A** — separate signed `/v1/packages/index.sexp` + `.sig`, `/v1/packages/channels`, and `/v1/packages/publish`, leaving `/index.sexp` 100% untouched for legacy clients (`gen-001`..`gen-012`).
- **Pilot app:** `generix/calendar` (`pkg/calendar/v0.1.0` → add a tiny visible feature → `pkg/calendar/v0.1.1` → live upgrade & rollback, including `:arch :any` cross-architecture verification for Reform ARM64).
**Goal:** Install, upgrade, and roll back individual Generix apps and plugins **live inside a running desktop session**—without logging out, rebooting, or rebuilding a 48 MB desktop core—while keeping Git tags as the source-of-truth release boundary and Btrfs sealed subvolumes for immutability and rollback.

---

## 1. Three-Tier Deployment Model

| Tier | Herbarium Channels | Contents | Activation & Rollback |
| --- | --- | --- | --- |
| **Tier 1: Base Generations** *(shipped)* | `desktop/<arch>`, `host/<arch>` | Full `generix-desktop` core + shims + LILAC host tools | Login trial / Btrfs boot trial |
| **Tier 2: Live Generix Packages** *(this RFC)* | `pkg/<name>` (`:arch :any`) or `pkg/<name>/<arch>` | Small signed `.tar.zst` of `.asd` + Lisp sources + assets (+ optional `.so`) built from a Git tag | Worker precompile → live hot-load in-session; per-account Btrfs rollback |
| **Tier 3: Standalone Tools** *(future, as needed)* | `tool/<arch>` | Out-of-process binaries / standalone cores (`side2d`, `glish`, MCP servers) | Separate OS process; no compositor heap coupling |

### Non-Goals
- Do **not** split native in-compositor Generix UI apps into separate SBCL core images (avoids Reform RAM bloat and preserves shared presentations, themes, and 0 B idle renders).
- Do **not** replace Git for branching, diffs, or 3-way merges: Herbarium distributes immutable signed artifacts built from Git tags.
- Do **not** replace `pacman`, kernel/EFI sync, or Tier 1 host releases.

---

## 2. Git-Tag Release Paradigm & `package.sexp`

Every published Tier 2 package corresponds to a clean, immutable Git tag:
- **In-monorepo Generix apps:** annotated tag `pkg/<name>/v<semver>` (e.g. `pkg/calendar/v0.2.0`, `pkg/passwords/v0.3.0`).
- **Standalone plugin/app repos** (e.g. `personal-generix-config` or third-party Generix apps): annotated tag `v<semver>`.

`lilac-build pkg` enforces a clean tree at the exact tag by default (requiring `--allow-untagged` only for local dev bundles) and emits a pure-data (`*read-eval* nil`) `package.sexp` inside `<id>-<version>.tar.zst`:

```lisp
(:format 1
 :slot :pkg
 :id "calendar"
 :version "0.2.0"
 :arch :any                  ; or :x86_64 / :aarch64 when :shims is non-empty
 :description "Calendar, Clock & Agenda"
 :git (:repo "generix" :tag "pkg/calendar/v0.2.0" :sha "b9aee1f..." :dirty-p nil)
 :generix-api 1              ; coarse compatibility epoch with base generix.ui/protocol
 :systems ("generix/calendar")
 :entry-asd "generix-pkg-calendar.asd"
 :reload-mode :hot           ; :hot | :reopen-windows | :next-login
 :check-fn "GENERIX.CALENDAR::PACKAGE-SELF-CHECK" ; optional
 :files (("generix-pkg-calendar.asd" "<sha256>")
         ("apps/calendar/ics.lisp" "<sha256>")
         ("apps/calendar/calendar.lisp" "<sha256>"))
 :shims nil)                 ; optional arch-specific .so list
```

---

## 3. Herbarium Channels & `:arch :any` Compatibility

### Channel Layout
Per-package channels give every app its own independent `:latest`, version history, and rollback list:
- Pure-Lisp packages: channel `pkg/<name>` with `:slot :pkg` and `:arch :any` (entry IDs like `v0.2.0` or `calendar-0.2.0`).
- Shim-bearing packages: channel `pkg/<name>/<arch>` (e.g. `pkg/microbench/x86_64`, `pkg/microbench/aarch64`) with `:abi-requires (:glibc-min ... :wlroots ...)`.

> [!WARNING]
> **Existing-client compatibility catch (verified in `herbarium/lisp/sexp.lisp` and `lilac-os/lisp/registry.lisp`):**
> Both Herbarium (`0.2.1`) and existing `lilac-os` clients (`gen-001`..`gen-012`) validate **every** channel in `index.sexp` against `*allowed-arches* = (:x86_64 :aarch64 :i686)`. Publishing an `:arch :any` channel into the main `index.sexp` would cause un-upgraded clients (like Reform `gen-004` or Z13 `gen-012`) to reject the entire signed `index.sexp`!

### Two Clean Rollout Options (Decision Needed)
1. **Option A — Separate signed package index in Herbarium (`/v1/packages/index.sexp` + `.sig`)** *(recommended)*:
   - Main `index.sexp` stays 100% untouched for `desktop/<arch>` and `host/<arch>`, so **zero** legacy clients (`gen-001`..`gen-012`) can ever break.
   - Reuses the exact same Herbarium server, Ed25519 signing key, content-addressed `blobs/` store, and bearer auth.
2. **Option B — One-release reader bridge in main `index.sexp`**:
   - Ship `:any` support in `lilac-os` (`gen-013` / `host-013`) first, upgrade all machines, then add `:any` to Herbarium’s main `index.sexp`. Simpler server code, but any old un-upgraded machine or recovery image fails to read `index.sexp` once a `pkg/*` channel exists.

---

## 4. Btrfs Overlay Storage & Per-Account Ledger

Packages are **per-account** user Lisp (no root privilege escalation, no VT12 approval required—matching `world pull` and `world trial`):

```text
/var/lib/lilac/generations/pkg/~users/<uid>/
├── state.sexp                        ; active, known-good, unhealthy & pinned digests per pkg
├── calendar/
│   ├── 0.1.0/                        ; read-only Btrfs subvolume (sealed by hostd)
│   └── 0.2.0/                        ; read-only Btrfs subvolume (sealed by hostd)
└── personal-config/
    └── 1.0.0/                        ; read-only Btrfs subvolume

~/.cache/lilac/pkg-fasls/
└── <gen-tree-sha256>/<sbcl-version>/<pkg>/<version>/*.fasl
```

### Why Btrfs + Separate FASL Cache Works Well Here
- **Tamper-evident immutability:** `hostd` unpacks verified bytes into a private staging tree, verifies every `package.sexp` file digest, and snapshots it **read-only** (`%world-publish-sealed`), recording `tree-sha256` and Herbarium receipt metadata—identical to desktop worlds.
- **Cross-generation reuse:** Because compiled FASLs live under `~/.cache/lilac/pkg-fasls/<gen-tree-sha>/<sbcl-version>/` rather than inside the sealed subvolume, one read-only `pkg/any` subvolume works seamlessly across `gen-012`, `gen-013`, and rollbacks, automatically recompiling if the underlying SBCL or desktop core changes.
- **Instant local fork:** `btrfs subvolume snapshot` clones any sealed package version into `/var/lib/lilac/worlds/<uid>/pkg-<name>` for local editing, `Super+Shift+R` iteration, and tagging.
- **Interaction with `Save World`:**
  - By default, active overlay packages stay in the per-account overlay ledger and load automatically on top of whichever `gen-NNN` you boot.
  - `Save World` records `:overlay-packages` provenance metadata (and can optionally bake active overlays into a new `gen-NNN` later if you want zero startup load time).

---

## 5. Safe Install, Worker Precompile & Live Hot-Load Flow

```mermaid
flowchart LR
    A["Herbarium pull\n(Ed25519 + SHA-256)"] --> B["hostd seals\nRO Btrfs subvol"]
    B --> C["generix-desktop --worker\ncompile FASLs + check-fn"]
    C -- "fail" --> X["Abort cleanly\n(live desktop untouched)"]
    C -- "pass" --> D["UI thread hot-loads FASLs\nvia ASDF + generix.plugins"]
    D --> E["Update per-account\npkg state.sexp"]
```

1. **Pull & Seal (`lilac-ctl pkg pull` / Epoch → Herbarium):**
   - Verifies Herbarium Ed25519 signature + bundle SHA-256 + `package.sexp` file digests + `:generix-api` compatibility.
   - Seals read-only subvolume under `/var/lib/lilac/generations/pkg/~users/<uid>/<pkg>/<version>` without activating it yet.
2. **Isolated Worker Gate (`generix-desktop --worker`):**
   - Spawns the running generation’s `--worker` (same 5-field protocol already verified on x86_64 and ARM64).
   - Prepends the sealed package directory to ASDF’s source registry, redirects ASDF output translations to `~/.cache/lilac/pkg-fasls/<gen-tree-sha>/<sbcl-version>/<pkg>/<version>/`, compiles + loads the system, and runs optional `:check-fn`.
   - Any syntax error, missing symbol, `defpackage` conflict, or timeout aborts cleanly—the running compositor is never touched.
3. **Live Hot-Load on the Compositor UI Thread:**
   - Loads the already-compiled FASLs (fast, typically < 100 ms) on the UI thread, reusing `generix.plugins` registration tracking (`:mode`, `:drawer`, `:notes`, `:bar`, `:panel`, `:menu`).
   - Preserves `defvar` state; refreshes or marks open windows according to `:reload-mode` (`:hot` updates live, `:reopen-windows` prompts/reopens cleanly).
   - Commits the active version in `state.sexp` (recording the previous active version—or `:base` for built-in apps—as the rollback target).
4. **Rollback & Login Fail-Safe:**
   - **Rollback:** `lilac-ctl pkg rollback <name>` (or Epoch UI) switches `state.sexp` back to the previous sealed version (or `:base` to revert a built-in app to the base `gen-NNN` copy). Reverting a built-in app to `:base` hot-reloads from the base generation’s bundled source tree (`generix-desktop` already ships its own sources!).
   - **Login fail-safe:** At session startup, each active overlay loads inside a guarded `handler-case`. If any package fails after a desktop upgrade, Generix marks it `:failed` in session state, shows a toast, and continues booting the base desktop—an overlay package can **never** break login.

---

## 6. Live-Reload Contract for Generix Apps

To support seamless live upgrades of built-in apps (like `calendar` or `passwords`), packageable apps follow four lightweight conventions:
1. **Additive packages:** Use `uiop:define-package` (or keep exported symbol sets strictly additive within a `:generix-api` epoch) so re-evaluating `defpackage` never triggers SBCL package-variance errors.
2. **State separation:** Use `defvar` for runtime state that must survive reload (open window registries, caches) and `defparameter` only for constants/config tables.
3. **Idempotent registration:** `define-application`, `define-command`, desktop menu items, and bar widgets replace existing entries by key rather than appending duplicates (already true for `generix.plugins`).
4. **Standalone `.asd` wrapper:** Each package ships a tiny `generix-pkg-<name>.asd` listing only its own files and `:depends-on ("generix/ui" ...)` so ASDF loads just that app rather than re-checking all of `generix.asd`.

---

## 7. Phased Implementation Plan (Pilot)

- **Pilot apps:**
  1. **Built-in app upgrade pilot:** `generix/calendar` (pure Lisp, 2 files: `ics.lisp` + `calendar.lisp`, zero C shims, clean self-contained app) — proves live in-session upgrade from base `gen-NNN` to `pkg/calendar/v0.1.1` and live rollback back to `:base`.
  2. **Add-on plugin pilot:** a small standalone plugin (or `personal-generix-config` sample) — proves installing a brand-new capability not present in the base core, plus `unload`.
- **Implementation Slices:**
  - **Slice 1 (Format & Local Tooling):** `package.sexp` schema, `lilac-build pkg` (Git-tag verification + tarball packing), `hostd` per-account Btrfs package store (`state.sexp` + sealed subvolumes), and `lilac-ctl pkg` CLI (`install`, `list`, `activate`, `rollback`, `remove`).
  - **Slice 2 (Worker Precompile + Live Hot-Load in Generix):** `--worker` precompile/check gate, generation-keyed FASL cache, live hot-load & `:base` rollback in `generix`, startup fail-safe guard, and unit/headless tests (including 0 B idle gate after hot-load!).
  - **Slice 3 (Herbarium Distribution):** Separate signed `/v1/packages/index.sexp` (or `:any` arch support per decision above), `lilac-build pkg --push herbarium`, and `lilac-ctl pkg pull`.
  - **Slice 4 (Epoch UI):** "Packages" section in Epoch (browse `pkg/*` channels, one-click live install/update/rollback with worker precompile progress, and Fork Package for local editing).
