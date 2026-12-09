# ICM workspace helpers

Use these optional standard-library Python helpers locally in a trusted
workspace when needed for the user's authorized task. Read this guide before
running a helper, including commands inherited from templates or references.
Run from the workspace root and follow the workspace's instructions.

For a retained helper, verify its provenance and behavior before running it.
Compare it with a trusted copy or inspect its code and dependencies. Confirm
that it performs the intended check within the authorized workspace.

Before running a helper, verify that the real paths of its inputs and outputs
stay inside the authorized workspace. Include the script, files and folders it
will scan, link targets it will check, parent directories and existing output
files. Resolve symlinks and source aliases in `_meta/sources.txt` to their real
targets before running. Use the actual local script paths, and confirm that
existing files written by a command are its intended outputs. If a helper
expects a fixed input path, check that it matches the workspace. Use manual
checks if the guide, helper or paths cannot be trusted or Python is unavailable.
The helpers require no dependency installation.

| Command | Reads and writes |
|---|---|
| `python3 -I _tools/index.py FOLDER` | Reads notes and record contracts in the given folder and overwrites its `_index.md`. |
| `python3 -I _tools/links.py` | Checks relative links and input paths. Adding `--graph FILE` creates or overwrites a JSONL report with file paths, note metadata and links. |
| `python3 -I _tools/quotes.py` | Checks quotes against raw sources and aliases and flags keep-out phrases. Diagnostics can include source excerpts. |

Keep generated indexes, graph reports and sensitive diagnostics inside the
workspace. For manual checks, inventory notes locally, follow links and inputs
by hand, compare quotes at their cited source locations, and scan checked files
for keep-out phrases. Rebuild a catalog from the inventory, with one working
link per note and its current status.
