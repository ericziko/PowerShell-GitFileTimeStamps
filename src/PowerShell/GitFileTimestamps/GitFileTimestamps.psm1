#Requires -Version 7.0
<#
    GitFileTimestamps
    -----------------
    Restores Windows CreationTime / LastWriteTime of tracked files from Git history:

        CreationTime  = date of the oldest commit that added the file (renames followed)
        LastWriteTime = date of the newest commit that changed the file's content

    Design notes
    - Exactly three Git processes per run (ls-files, status, log), no matter how many files.
    - Git output is read as raw UTF-8 with -z (NUL-separated, never quoted), so file names with
      emoji, accents, CJK, spaces, quotes, etc. round-trip exactly. No paths are ever passed to
      Git on the command line, so there are no argument-encoding problems either.
    - Files with uncommitted changes are left alone (their timestamps reflect real local edits).
    - Timestamps are only written when they differ, so repeated runs are cheap.
#>

Set-StrictMode -Version Latest

$script:HookMarker = '# managed-by: GitFileTimestamps'
$script:HookNames  = 'post-checkout', 'post-merge', 'post-rewrite'

#region Private helpers

function Invoke-GitRaw {
    <#
        Runs git with an exact argument list and returns stdout decoded as UTF-8.
        Uses Process directly (not the PowerShell native-command pipeline) so the output is
        neither split into lines nor decoded with the console code page.
    #>
    param(
        [Parameter(Mandatory)] [string]   $WorkingDirectory,
        [Parameter(Mandatory)] [string[]] $Arguments
    )

    $psi = [System.Diagnostics.ProcessStartInfo]::new('git')
    $psi.WorkingDirectory       = $WorkingDirectory
    $psi.UseShellExecute        = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    $psi.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)
    $psi.StandardErrorEncoding  = [System.Text.UTF8Encoding]::new($false)
    # Settings that could change the output format are pinned here.
    foreach ($a in @('-c', 'core.quotePath=false', '-c', 'color.ui=false', '-c', 'log.showSignature=false')) {
        $psi.ArgumentList.Add($a)
    }
    foreach ($a in $Arguments) { $psi.ArgumentList.Add($a) }

    $proc = [System.Diagnostics.Process]::Start($psi)
    try {
        # Read both streams concurrently to avoid pipe-buffer deadlocks.
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $proc.WaitForExit()
        $stdout = $outTask.GetAwaiter().GetResult()
        $stderr = $errTask.GetAwaiter().GetResult()
        if ($proc.ExitCode -ne 0) {
            throw "git $($Arguments -join ' ') failed ($($proc.ExitCode)): $($stderr.Trim())"
        }
        return $stdout
    }
    finally {
        $proc.Dispose()
    }
}

function Get-GitRepositoryRoot {
    param([Parameter(Mandatory)] [string] $Path)

    $resolved = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).ProviderPath
    $root = (Invoke-GitRaw -WorkingDirectory $resolved -Arguments @('rev-parse', '--show-toplevel')).Trim()
    if (-not $root) { throw "Not inside a Git work tree: $resolved" }
    return [System.IO.Path]::GetFullPath($root)
}

function Get-GitFileHistory {
    <#
        Single pass over `git log --name-status -M -z` (newest -> oldest).
        Returns a hashtable:
            Paths    : string[]  repo-relative tracked paths ('/' separators)
            Created  : long[]    unix seconds of oldest add (0 = no history)
            Modified : long[]    unix seconds of newest content change (0 = no history)
    #>
    param(
        [Parameter(Mandatory)] [string] $Root,
        [ValidateSet('Author', 'Committer')] [string] $DateSource = 'Author'
    )

    # 1. Currently tracked paths -> index.
    $lsOut = Invoke-GitRaw -WorkingDirectory $Root -Arguments @('ls-files', '-z')
    $index = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::Ordinal)
    $paths = [System.Collections.Generic.List[string]]::new()
    foreach ($p in $lsOut.Split([char]0, [System.StringSplitOptions]::RemoveEmptyEntries)) {
        if (-not $index.ContainsKey($p)) {      # unmerged entries appear once per stage
            $index[$p] = $paths.Count
            $paths.Add($p)
        }
    }

    $count    = $paths.Count
    $created  = [long[]]::new($count)
    $modified = [long[]]::new($count)

    # 2. Name under which each current file is known at the point in history being walked.
    #    Starts as identity; renames re-point the key to the older name as we walk back.
    $track = [System.Collections.Generic.Dictionary[string, int]]::new($index, [System.StringComparer]::Ordinal)

    $dateFormat = if ($DateSource -eq 'Committer') { '%ct' } else { '%at' }
    $logOut = Invoke-GitRaw -WorkingDirectory $Root -Arguments @(
        'log', '-z', '--name-status', '-M', '--date-order',
        '--diff-merges=off', '--no-relative', '--no-ext-diff', '--no-textconv',
        "--format=%x1e$dateFormat"
    )

    $nul     = [char]0
    $renames = [System.Collections.Generic.List[object]]::new()

    foreach ($record in $logOut.Split([char]0x1e, [System.StringSplitOptions]::RemoveEmptyEntries)) {
        $headerEnd = $record.IndexOf($nul)
        if ($headerEnd -lt 0) { continue }                      # commit without file changes
        $time = [long]$record.Substring(0, $headerEnd)

        $tokens = $record.Substring($headerEnd + 1).TrimStart("`n").Split($nul)
        $renames.Clear()
        $i = 0
        while ($i -lt $tokens.Length) {
            $status = $tokens[$i]
            if ($status.Length -eq 0) { $i++; continue }
            $kind = $status[0]

            if ($kind -eq [char]'R' -or $kind -eq [char]'C') {
                $old = $tokens[$i + 1]; $new = $tokens[$i + 2]; $i += 3
                $id = 0
                if ($track.TryGetValue($new, [ref]$id)) {
                    # R100 = pure rename (content unchanged); anything lower changed content.
                    if ($modified[$id] -eq 0 -and $status -ne 'R100' -and $status -ne 'C100') { $modified[$id] = $time }
                    if ($kind -eq [char]'R') {
                        $renames.Add([System.Tuple]::Create($old, $new, $id))
                    }
                    else {
                        $created[$id] = $time                  # copy = new file
                    }
                }
                continue
            }

            $path = $tokens[$i + 1]; $i += 2
            $id = 0
            if (-not $track.TryGetValue($path, [ref]$id)) { continue }
            switch ($kind) {
                'A' {
                    $created[$id] = $time                       # keep overwriting -> oldest add wins
                    if ($modified[$id] -eq 0) { $modified[$id] = $time }
                }
                { $_ -eq 'M' -or $_ -eq 'T' } {
                    if ($modified[$id] -eq 0) { $modified[$id] = $time }
                }
                # 'D' (deleted at this point in history) needs nothing.
            }
        }

        # Apply renames after the whole commit so swaps (a->b, b->a) resolve correctly.
        if ($renames.Count -gt 0) {
            foreach ($r in $renames) { [void]$track.Remove($r.Item2) }
            foreach ($r in $renames) {
                if ($track.ContainsKey($r.Item1)) {
                    # Old name is already followed for another current file; lineage ends here.
                    $created[$r.Item3] = $time
                }
                else {
                    $track[$r.Item1] = $r.Item3
                }
            }
        }
    }

    # A file whose only history is a rename from a never-added name (shallow clone boundary)
    # still has a modified time; fall back so CreationTime is never left unset in that case.
    for ($k = 0; $k -lt $count; $k++) {
        if ($created[$k] -eq 0 -and $modified[$k] -ne 0) { $created[$k] = $modified[$k] }
    }

    return @{ Paths = $paths.ToArray(); Created = $created; Modified = $modified }
}

function Get-GitDirtyPaths {
    # Tracked files with staged or unstaged changes (both sides of renames).
    param([Parameter(Mandatory)] [string] $Root)

    $set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $out = Invoke-GitRaw -WorkingDirectory $Root -Arguments @(
        'status', '--porcelain=v1', '-z', '--untracked-files=no', '--ignore-submodules=all'
    )
    $tokens = $out.Split([char]0)
    for ($i = 0; $i -lt $tokens.Length; $i++) {
        $t = $tokens[$i]
        if ($t.Length -lt 4) { continue }
        [void]$set.Add($t.Substring(3))
        if ($t[0] -eq [char]'R' -or $t[0] -eq [char]'C') {
            $i++
            if ($i -lt $tokens.Length) { [void]$set.Add($tokens[$i]) }
        }
    }
    return , $set
}

#endregion

function Restore-GitFileTimestamp {
    <#
    .SYNOPSIS
        Sets CreationTime and/or LastWriteTime of tracked files from Git commit history.

    .DESCRIPTION
        CreationTime  <- oldest commit that added the file (following renames).
        LastWriteTime <- newest commit that changed the file's content.
        Files with uncommitted changes, symlinks/reparse points, submodules and files with
        no committed history are skipped. Only differing timestamps are written.

    .PARAMETER RepositoryPath
        Any path inside the work tree. Defaults to the current directory.

    .PARAMETER Property
        Which timestamps to restore. Default: CreationTime and LastWriteTime.

    .PARAMETER DateSource
        Author (default) or Committer date.

    .PARAMETER IncludeModified
        Also restore timestamps on files that have uncommitted changes.

    .PARAMETER PassThru
        Emit one object per file whose timestamps were (or with -WhatIf, would be) changed.

    .PARAMETER Quiet
        No progress bar and no summary object. Used by the Git hooks.

    .EXAMPLE
        Restore-GitFileTimestamp -WhatIf

    .EXAMPLE
        Restore-GitFileTimestamp -RepositoryPath C:\src\vault -Property CreationTime -PassThru
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Low')]
    param(
        [Parameter(Position = 0)]
        [string] $RepositoryPath = '.',

        [ValidateSet('CreationTime', 'LastWriteTime')]
        [string[]] $Property = @('CreationTime', 'LastWriteTime'),

        [ValidateSet('Author', 'Committer')]
        [string] $DateSource = 'Author',

        [switch] $IncludeModified,
        [switch] $PassThru,
        [switch] $Quiet
    )

    if (-not $IsWindows) {
        throw 'Restore-GitFileTimestamp is Windows-only (CreationTime cannot be set reliably elsewhere).'
    }

    $sw   = [System.Diagnostics.Stopwatch]::StartNew()
    $root = Get-GitRepositoryRoot -Path $RepositoryPath

    if ((Invoke-GitRaw -WorkingDirectory $root -Arguments @('rev-parse', '--is-shallow-repository')).Trim() -eq 'true') {
        Write-Warning 'Shallow clone: history is truncated, so dates for older files will be too recent.'
    }

    $history = Get-GitFileHistory -Root $root -DateSource $DateSource
    $dirty   = if ($IncludeModified) {
        [System.Collections.Generic.HashSet[string]]::new()
    } else {
        Get-GitDirtyPaths -Root $root
    }

    $setCreation = $Property -contains 'CreationTime'
    $setWrite    = $Property -contains 'LastWriteTime'
    $epoch       = [DateTime]::UnixEpoch
    $skipAttrs   = [System.IO.FileAttributes]::Directory -bor [System.IO.FileAttributes]::ReparsePoint

    $paths = $history.Paths
    $total = $paths.Length
    $stats = [ordered]@{ Updated = 0; Unchanged = 0; Modified = 0; NoHistory = 0; Skipped = 0; Failed = 0 }
    $writeTimeChanged = $false
    $showProgress = -not $Quiet -and $total -gt 500
    $activity = 'Restoring Git file timestamps'

    try {
        for ($i = 0; $i -lt $total; $i++) {
            $rel = $paths[$i]

            if ($showProgress -and ($i % 500) -eq 0) {
                Write-Progress -Activity $activity -Status "$i of $total" -PercentComplete ($i * 100 / $total)
            }

            if ($history.Created[$i] -eq 0) { $stats.NoHistory++; continue }
            if ($dirty.Contains($rel))       { $stats.Modified++;  continue }

            $full = [System.IO.Path]::Join($root, $rel)
            try {
                $attrs = [System.IO.File]::GetAttributes($full)
            }
            catch [System.IO.FileNotFoundException], [System.IO.DirectoryNotFoundException] {
                $stats.Skipped++; continue                    # sparse checkout / skip-worktree
            }
            if ($attrs -band $skipAttrs) { $stats.Skipped++; continue }

            $wantCreated  = $epoch.AddSeconds($history.Created[$i])
            $wantModified = $epoch.AddSeconds($history.Modified[$i])

            $fixCreation = $setCreation -and [System.IO.File]::GetCreationTimeUtc($full)  -ne $wantCreated
            $fixWrite    = $setWrite    -and [System.IO.File]::GetLastWriteTimeUtc($full) -ne $wantModified
            if (-not ($fixCreation -or $fixWrite)) { $stats.Unchanged++; continue }

            $what = @(
                if ($fixCreation) { "CreationTime=$($wantCreated.ToString('u'))" }
                if ($fixWrite)    { "LastWriteTime=$($wantModified.ToString('u'))" }
            ) -join ', '

            if (-not $PSCmdlet.ShouldProcess($rel, "Set $what")) {
                if ($PassThru) {
                    [pscustomobject]@{ Path = $rel; CreationTimeUtc = $wantCreated; LastWriteTimeUtc = $wantModified; Applied = $false }
                }
                continue
            }

            try {
                if ($fixCreation) { [System.IO.File]::SetCreationTimeUtc($full, $wantCreated) }
                if ($fixWrite)    { [System.IO.File]::SetLastWriteTimeUtc($full, $wantModified); $writeTimeChanged = $true }
                $stats.Updated++
                if ($PassThru) {
                    [pscustomobject]@{ Path = $rel; CreationTimeUtc = $wantCreated; LastWriteTimeUtc = $wantModified; Applied = $true }
                }
            }
            catch {
                $stats.Failed++
                Write-Warning "$rel : $($_.Exception.Message)"
            }
        }
    }
    finally {
        if ($showProgress) { Write-Progress -Activity $activity -Completed }
    }

    # LastWriteTime is part of Git's index stat cache. Refresh it now so the next `git status`
    # doesn't re-hash every touched file (the work tree stays clean either way).
    if ($writeTimeChanged) {
        try { [void](Invoke-GitRaw -WorkingDirectory $root -Arguments @('update-index', '-q', '--refresh')) }
        catch { Write-Verbose "git update-index --refresh: $($_.Exception.Message)" }
    }

    $sw.Stop()
    if (-not $Quiet -and -not $PassThru) {
        $summary = [ordered]@{ Repository = $root; Files = $total }
        foreach ($k in $stats.Keys) { $summary[$k] = $stats[$k] }
        $summary.Elapsed = $sw.Elapsed
        [pscustomobject]$summary
    }
}

function Install-GitFileTimestampHook {
    <#
    .SYNOPSIS
        Installs post-checkout, post-merge and post-rewrite hooks that run Restore-GitFileTimestamp.

    .DESCRIPTION
        Copies this module into <hooks dir>\GitFileTimestamps\ and writes small sh shims (LF line
        endings, no BOM) into the repository's hooks directory (respects core.hooksPath).
        Existing hooks that were not written by this installer are left alone unless -Force,
        in which case they are renamed to <name>.bak-<timestamp>, never deleted.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Position = 0)]
        [string] $RepositoryPath = '.',
        [switch] $Force
    )

    $root     = Get-GitRepositoryRoot -Path $RepositoryPath
    $hooksDir = (Invoke-GitRaw -WorkingDirectory $root -Arguments @('rev-parse', '--path-format=absolute', '--git-path', 'hooks')).Trim()
    $srcHooks = Join-Path $PSScriptRoot 'hooks'
    $modDir   = Join-Path $hooksDir 'GitFileTimestamps'
    $utf8     = [System.Text.UTF8Encoding]::new($false)

    if ($PSCmdlet.ShouldProcess($modDir, 'Copy GitFileTimestamps module')) {
        [void](New-Item -ItemType Directory -Path $modDir -Force)
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'GitFileTimestamps.psm1') -Destination $modDir -Force
    }

    foreach ($name in $script:HookNames) {
        $target = Join-Path $hooksDir $name
        if ((Test-Path -LiteralPath $target) -and
            -not (Select-String -LiteralPath $target -SimpleMatch $script:HookMarker -Quiet)) {
            if (-not $Force) {
                Write-Warning "$target already exists and was not installed by GitFileTimestamps. Skipped (use -Force to back it up and replace it, or call the module from it yourself)."
                continue
            }
            $backup = "$target.bak-$(Get-Date -Format yyyyMMddHHmmss)"
            if ($PSCmdlet.ShouldProcess($target, "Rename existing hook to $backup")) {
                Move-Item -LiteralPath $target -Destination $backup
            }
        }

        if ($PSCmdlet.ShouldProcess($target, 'Write hook')) {
            # Normalize to LF: Git for Windows' sh chokes on CRLF in a shebang line.
            $text = [System.IO.File]::ReadAllText((Join-Path $srcHooks $name)).Replace("`r`n", "`n")
            [System.IO.File]::WriteAllText($target, $text, $utf8)
        }
    }

    Write-Verbose "Hooks installed in $hooksDir"
}

function Uninstall-GitFileTimestampHook {
    <#
    .SYNOPSIS
        Removes hooks written by Install-GitFileTimestampHook (only files carrying its marker)
        and the copied module folder.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param(
        [Parameter(Position = 0)]
        [string] $RepositoryPath = '.'
    )

    $root     = Get-GitRepositoryRoot -Path $RepositoryPath
    $hooksDir = (Invoke-GitRaw -WorkingDirectory $root -Arguments @('rev-parse', '--path-format=absolute', '--git-path', 'hooks')).Trim()

    foreach ($name in $script:HookNames) {
        $target = Join-Path $hooksDir $name
        if ((Test-Path -LiteralPath $target) -and
            (Select-String -LiteralPath $target -SimpleMatch $script:HookMarker -Quiet) -and
            $PSCmdlet.ShouldProcess($target, 'Remove hook')) {
            Remove-Item -LiteralPath $target
        }
    }

    $modDir = Join-Path $hooksDir 'GitFileTimestamps'
    if ((Test-Path -LiteralPath $modDir) -and $PSCmdlet.ShouldProcess($modDir, 'Remove module copy')) {
        Remove-Item -LiteralPath $modDir -Recurse
    }
}

Export-ModuleMember -Function Restore-GitFileTimestamp, Install-GitFileTimestampHook, Uninstall-GitFileTimestampHook
