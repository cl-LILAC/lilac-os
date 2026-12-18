# Desktop generation runtime

A desktop generation is the unit of compilation. The registry builder and
the desktop and hardware image profiles use the same assembly path.
Reform uses its native aarch64 build of the same archive.

## Building a generation

Run these commands from the lilac-os checkout with matching Generix and
cl-side2 checkouts. The initial build uses the distribution SBCL installed
under /usr, its contrib directory and its license. Every invocation of the
desktop compiler disables system and user init files. It gets a new HOME
and ASDF cache and an explicit source registry.

    make build-generix-core GENERIX_DIR=../generix CL_SIDE2_DIR=../cl-side2

This builds build/gen-001.tar.zst, extracts it into build/gen-001 and
links build/generix-desktop to the executable there. The default rebuilds
the native shims with one make job. Set REBUILD_SHIMS=0 to reuse a
matching set already built in the Generix checkout. Set SIDE2_BIN and
SAMEBOY_LIB to include matching optional binaries.

To create a different archive after building the CLI, use the same
directories with the desired ID.

    CL_SIDE2_DIR=../cl-side2 build/lilac-build desktop --id gen-042 \
      --generix-dir ../generix --lilac-os-dir . --rebuild-shims \
      --output build/gen-042.tar.zst

## Contents and startup

| Relative path | Purpose |
| --- | --- |
| generix-desktop | Saved SBCL image and application entry point |
| generix.asd, lisp/, apps/, assets/, scripts/ | Generix sources and runtime assets |
| sources/cl-side2/ | Matching cl-side2 ASD and client sources |
| sources/lilac-os/ | Matching cl-lblm ASD, Lisp, plugins and build scripts |
| toolchain/ | SBCL executable, clean core, contributed systems and license |
| build/, bin/, lib/ | Matching native shims, boot ROMs and optional helpers |
| .lilac/changes.lisp | Optional ordered definition journal |
| bundle-manifest.sexp | Source locations, compiler version, architecture, shims and lineage |

The runtime resolves its root from its own executable. It resets the
source registry and ASDF output translations, verifies all three ASDs,
then marks the embedded systems immutable so loading a plugin cannot
recompile the desktop. The source-roots plist is relative to the
generation. The build-roots plist maps compiler debug locations to those
relative paths. Build paths need never exist on the target.

Generix SANDBOX launches that executable with --worker. This path serves
only the framed stdin/stdout protocol and skips display, configuration,
plugins and session startup. A bare evaluation launches the clean bundled
SBCL with the transport alone. The worker is a separate Lisp process
running with the desktop user's OS permissions.

## Saving code

Save World runs as the desktop user and executes that user's Lisp code.
It captures the working tree in a private staging directory, checks the
copy against its source, removes the old executable and host-owned
metadata, and starts the staged SBCL. The compiler loads cl-lblm,
cl-side2 and Generix, records source locations, then loads the UTF-8
journal once in order. Each entry sets its own package. A later
definition can supersede an earlier entry or a source definition.
Removing a journal entry takes effect on the next clean build.

The builder checks the new worker's greeting, verifies the staged input
bytes and modes again and atomically publishes the archive. Editing the
working tree after capture affects the next save. A compiler error,
unsupported link or failed probe leaves any previous archive in place.
Only bin/side2 and bin/side2ctl may be symbolic links, each to side2d.
Hostd separately validates the parent and installs the archive.
Restoring the image starts a fresh session. A working tree cannot
capture live threads, windows, sockets or GPU handles.

An older bundle needs the matching source trees and recorded SBCL
version to support saving. If such a bundle lacks the toolchain, the
builder stages /usr/bin/sbcl with its clean core and checks the exact
version before compiling. A missing ASD or version mismatch stops the
save. Opaque prebuilt cores lack verifiable source metadata.

## Focused verification

With prebuilt native shims and as a non-root user, run

    make test-world-runtime REBUILD_SHIMS=0 GENERIX_DIR=../generix CL_SIDE2_DIR=../cl-side2

The test builds two real images, exercises nested workers against
poisoned checkout paths, and checks a changed key name, a removed
function, ordered UTF-8 definitions, helpers, assets, failed saves and
an unchanged parent. It opens no display and touches no live generations.
