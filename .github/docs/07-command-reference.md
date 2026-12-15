# Command Reference

Every command in one place. All commands are run from the project root unless noted.

---

## make init

Initialises all git submodules recursively and configures the git pre-commit hook.
Run this once after cloning.

```bash
make init
```

After running, every `git commit` will automatically run the full test suite first.
If any test fails, the commit is aborted. To skip in an emergency:

```bash
git commit --no-verify
```

---

## make add-upstream

Adds the template repository as an `upstream` remote. Run once after cloning if
you want to be able to pull future template improvements. Safe to run multiple
times — skips silently if upstream is already configured.

```bash
make add-upstream
```

---

## make upstream-sync

Fetches and merges the latest changes from the template repository into your
current branch. Runs the full test suite automatically after a successful merge.

```bash
make upstream-sync
```

If merge conflicts occur, the command stops and tells you exactly what to do:
resolve the conflicting files, `git add` them, then `git commit`. After that,
run `bash scripts/test.sh` to verify everything still works.

Requires `make add-upstream` to have been run first.

---

## make new-app

Creates a new sub-project. Interactive when run without arguments.

```bash
# Interactive (recommended)
make new-app

# C firmware app
make new-app TYPE=c APP=<appname> BOARD=<boardname>
make new-app TYPE=c APP=<appname> BOARD=<boardname> SHARED=<sharedname>

# Shared C library
make new-app TYPE=shared NAME=<sharedname>

# TypeScript app
make new-app TYPE=ts APP=<appname>
```

---

## make build

Compiles firmware. Automatically builds libopencm3 first if the `.a` is missing.

```bash
make build                       # build all C apps
make build APP=<appname>         # build one app
make build APP=<appname> V=1     # verbose

# From inside an app directory:
make
make build
```

---

## make clean

Removes compiled output. Does not touch libopencm3.

```bash
make clean                       # clean all C apps
make clean APP=<appname>         # clean one app
```

---

## make flash

Flashes firmware. Checks for a connected probe first.

```bash
make flash APP=<appname>                         # use default tool
make flash APP=<appname> TOOL=openocd            # OpenOCD / ST-Link
make flash APP=<appname> TOOL=jlink              # J-Link
make flash APP=<appname> TOOL=openocd SERIAL=xxx # specific ST-Link

# From inside an app directory:
make flash
make flash TOOL=jlink
make flash SERIAL=066DFF...
```

---

## make add-shared

Links a shared library into an existing C app.

```bash
make add-shared                                  # interactive
make add-shared APP=<appname> SHARED=<sharedname>
```

---

## make change-board

Changes which board a C app targets. Cleans, regenerates VSCode configs, and rebuilds.

```bash
make change-board                                # interactive
make change-board APP=<appname> BOARD=<boardname>
```

---

## make add-board

Registers a new board. Interactive when run without arguments.

```bash
make add-board    # interactive (recommended)
```

After running: edit `boards/<boardname>/linker.ld` with correct Flash/RAM sizes,
and optionally add an SVD file. See [Managing Boards](04-boards.md).

---

## make remove-board

Removes a board. Fails if any app uses it or if it is the last board.
Regenerates VSCode configs automatically.

```bash
make remove-board                # interactive — numbered list
make remove-board BOARD=<boardname>
```

---

## make vscode

Regenerates VSCode configuration. Preserves `settings.json`.

```bash
make vscode
```

Run after: `make new-app`, `make change-board`, `make add-board`, `make remove-board`.

---

## make list-apps

Shows all C apps, shared libraries, and available boards.

```bash
make list-apps
```

---

## TypeScript app commands

From inside a TypeScript app directory:

Needs Node 22.18 or newer (`nvm use` reads `.nvmrc`).

```bash
npm start        # run src/index.ts (Node runs it as it is, no build)
npm run check    # check the types with tsc
```

---

## Inspecting Makefile variables

From inside any C app directory, you can print the value of any Makefile variable:

```bash
make print-TGT_CFLAGS
make print-LIB_LDFLAGS
make print-MCU_FAMILY
make print-LIB_ARCHIVES
```

Useful for debugging build issues.

---

## Testing

### Running the test suite manually

```bash
bash scripts/test.sh
```

Runs 100 tests across 15 sections — project structure, board configs, all make
commands, board mismatch enforcement, shim generation, and more. Runs entirely
inside a temporary directory. Your project is never modified. Takes under 10 seconds.

### Pre-commit hook

After running `make init`, the test suite runs automatically before every
`git commit`. If any test fails, the commit is aborted with a clear message:

```
==> Running test suite before commit...

ERROR: Tests failed. Commit aborted.
       Fix the failing tests and try again.
       To skip tests (not recommended): git commit --no-verify
```

The hook is stored in `.githooks/pre-commit` which is committed to the repository.
`make init` configures git to use `.githooks/` instead of `.git/hooks/`, so the
hook activates automatically for every developer who clones and runs `make init`.
