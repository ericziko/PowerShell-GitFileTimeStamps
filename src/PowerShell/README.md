# README.md

Restore Windows file timestamps from Git history, by hand or automatically after checkout, merge, pull and rebase.

| Windows property | Set from                                                                                          |
| ---------------- | ------------------------------------------------------------------------------------------------- |
| `CreationTime`   | The oldest commit that **added** the file. Renames and moves are followed.                        |
| `LastWriteTime`  | The newest commit that **changed the file's content**. A pure move/rename (`R100`) doesn't count. |
| `LastAccessTime` | Left alone.                                                                                       |

Requires **Windows** and **PowerShell 7+**, plus Git for Windows (2.31 or newer).

## Contents

```
PowerShell/
├── README.md
└── GitFileTimestamps/
    ├── GitFileTimestamps.psm1      # the module
    └── hooks/
        ├── post-checkout           # checkout / switch / clone*
        ├── post-merge              # merge / pull (merge or fast-forward)
        └── post-rewrite            # rebase / pull --rebase
```

The module exports three functions:

| Function                         | Purpose                              |
| -------------------------------- | ------------------------------------ |
| `Restore-GitFileTimestamp`       | Do the work.                         |
| `Install-GitFileTimestampHook`   | Install the hooks into a repository. |
| `Uninstall-GitFileTimestampHook` | Remove them again.                   |

## Quick start

```powershell
Import-Module .\GitFileTimestamps\GitFileTimestamps.psm1

cd C:\path\to\repo

Restore-GitFileTimestamp -WhatIf          # preview
Restore-GitFileTimestamp                  # apply (prints a summary)
Install-GitFileTimestampHook              # keep it applied automatically from now on
```

Example summary (the numbers are illustrative):

```text
Repository : C:\src\ziko-second-brain
Files      : 15618
Updated    : 15391
Unchanged  : 0
Modified   : 2        # uncommitted changes -> skipped
NoHistory  : 9        # staged but never committed -> skipped
Skipped    : 216      # symlinks, submodules, sparse-checkout gaps
Failed     : 0
Elapsed    : 00:00:02.41
```

## `Restore-GitFileTimestamp`

```powershell
Restore-GitFileTimestamp [[-RepositoryPath] <string>]
                         [-Property CreationTime, LastWriteTime]
                         [-DateSource Author | Committer]
                         [-IncludeModified] [-PassThru] [-Quiet]
                         [-WhatIf] [-Confirm]
```

| Parameter          | Default  | Notes                                                                                                 |
| ------------------ | -------- | ----------------------------------------------------------------------------------------------------- |
| `-RepositoryPath`  | `.`      | Any folder inside the work tree.                                                                      |
| `-Property`        | both     | For example, `-Property CreationTime` restores only creation times.                                   |
| `-DateSource`      | `Author` | `Committer` gives the date the commit landed, which changes when you rebase or amend.                 |
| `-IncludeModified` | off      | By default, files with uncommitted changes are skipped so that their real edit time is kept.          |
| `-PassThru`        | off      | Emits `Path, CreationTimeUtc, LastWriteTimeUtc, Applied` for every file it changed (or would change). |
| `-Quiet`           | off      | No progress bar and no summary. The hooks use this.                                                   |

Examples:

```powershell
# What would change, as a table
Restore-GitFileTimestamp -WhatIf -PassThru | Format-Table

# Only creation times, using committer dates
Restore-GitFileTimestamp C:\src\vault -Property CreationTime -DateSource Committer

# Check the result
Get-ChildItem -Recurse -File | Select-Object FullName, CreationTime, LastWriteTime
```

## Hooks

```powershell
Install-GitFileTimestampHook                     # current repo
Install-GitFileTimestampHook C:\src\vault -Force # replace foreign hooks (backed up as <hook>.bak-<timestamp>)
Uninstall-GitFileTimestampHook                   # removes only hooks this installer wrote
```

The installer:

- Finds the hooks folder with `git rev-parse --git-path hooks`, so it respects `core.hooksPath` and works in worktrees.
- Copies the module to `<hooks>\GitFileTimestamps\`. Each repository is self-contained and needs no global install. **Run the installer again after you update the module.**
- Writes the shims with LF line endings and no BOM. A CRLF shebang breaks Git for Windows' `sh`.
- Never overwrites a hook it didn't write unless you pass `-Force`, and even then it renames the old hook instead of deleting it.

| Hook            | Fires on                                         | Notes                                                      |
| --------------- | ------------------------------------------------ | ---------------------------------------------------------- |
| `post-checkout` | `checkout`, `switch`, `restore --source`, clone* | Skipped while a rebase is in progress.                     |
| `post-merge`    | `merge`, `pull`                                  | Covers fast-forwards too.                                  |
| `post-rewrite`  | `rebase`, `pull --rebase`                        | `amend` is ignored because it doesn't touch the work tree. |

\* Hooks don't exist yet during `git clone`. Run `Restore-GitFileTimestamp` once after cloning, then `Install-GitFileTimestampHook`.

To skip the hooks for a single command:

```powershell
$env:GIT_FILE_TIMESTAMPS_DISABLE = '1'; git pull; Remove-Item Env:GIT_FILE_TIMESTAMPS_DISABLE
```

If `pwsh` isn't on `PATH`, the hooks exit silently and never block Git.

No hook fires after `git reset --hard`, `git stash pop` or `git restore <file>`. Run `Restore-GitFileTimestamp` yourself after those if you care.

### Using it from an existing hook

If you already have a `post-checkout` hook, don't replace it. Add the call to it instead:

```sh
GFT_MODULE="C:/path/to/GitFileTimestamps.psm1" \
  pwsh -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass \
  -Command 'Import-Module -Name $env:GFT_MODULE; Restore-GitFileTimestamp -Quiet'
```

## How it works and why it's fast

The approach in the original transcript runs `git log --follow` once per file, which means 15,000 Git processes for a 15,000-file vault. This module runs **three** Git processes in total, whatever the size of the repository:

1. `git ls-files -z` lists the tracked files.
2. `git status --porcelain -z` lists files with uncommitted changes, which are skipped.
3. `git log -z --name-status -M --date-order` reads the whole history in one pass, from newest to oldest:
   - `A` records an addition, and the oldest addition wins.
   - `M` or `T`, or a rename below 100% similarity, records a content change, and the newest change wins.
   - `R` (a rename) moves the tracked name back to the old path so that earlier history is followed. Renames inside one commit are applied together, so a swap (`a→b`, `b→a`) resolves correctly.

Then it writes timestamps only where they differ, and finishes with `git update-index -q --refresh`. That refresh matters: `LastWriteTime` is part of Git's index stat cache, so without it the next `git status` would re-hash every file it touched. The work tree stays clean either way, because only metadata changes.

Measured on this vault (15,618 files, 2,097 commits): **0.85 s** for the history pass on macOS. On Windows, add the per-file timestamp writes. Later runs only touch files whose timestamps differ.

### Emoji and Unicode file names

- Git output is read straight from the process as UTF-8 bytes, bypassing the console code page and PowerShell's native-command line splitting.
- `-z` output is NUL-separated and never quoted or escaped, so `🚀 rocket note.md`, `🤖❓…`, `ünïcode 日本.md`, spaces, quotes and brackets all arrive exactly as they are.
- No file path is ever passed to Git as an argument, so there's no command-line encoding problem either.
- The timestamps are set with `[IO.File]::Set*TimeUtc`, which uses the wide-character Windows APIs.

## Behaviour notes and limits

| Situation                                                       | Result                                                                                                                       |
| --------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------- |
| Renamed or moved files                                          | Followed. Uses Git's default 50% similarity, the same as `git log -M`.                                                       |
| Copied files (for example, a note made from a template)         | Treated as new files. This is deliberate: `git log --follow` would date every daily note to when the _template_ was created. |
| Deleted and later re-added at the same path                     | The **oldest** addition wins.                                                                                                |
| Uncommitted changes                                             | Skipped, unless `-IncludeModified` is passed.                                                                                |
| Symlinks, junctions, submodules, sparse-checkout gaps           | Skipped.                                                                                                                     |
| Shallow clones                                                  | A warning is shown, and dates are too recent for older files. Run `git fetch --unshallow`.                                   |
| Branchy history with renames on one branch and edits on another | Mostly correct. Linear history is exact.                                                                                     |
| Very large commits (over 1,000 files)                           | Git may skip rename detection for that commit; raise `diff.renameLimit` if it matters.                                       |

## Suggestions

1. **Obsidian**: Obsidian and many plugins show a file's creation and modification times from the filesystem (`ctime` and `mtime`). After a fresh clone on a new Windows machine, run `Restore-GitFileTimestamp` once **with Obsidian closed**, then reopen the vault. Notes then sort by their real age instead of the clone date.
2. **New clones with the hooks already in place**: run `Install-GitFileTimestampHook` once in any repository, then copy that repository's `.git\hooks\post-*` files and its `GitFileTimestamps\` folder into `C:\Users\<you>\.git-template\hooks\`. Then run `git config --global init.templateDir C:/Users/<you>/.git-template`. Every new clone gets the hooks, and `post-checkout` restores the timestamps at the end of the clone.
3. **Windows Defender** scanning can dominate the first full run on a large repository. Later runs are incremental in effect, because unchanged timestamps aren't rewritten.
