# Interlocks: running processes, in-flight updates, open files, sentinel scan.

function Get-WinnowProcessMap {
    <#
    .SYNOPSIS
    Snapshot of running processes with resolvable image paths. Cached per scan.
    #>
    param([switch]$Refresh)

    if ($script:WinnowProcessMap -and -not $Refresh) { return $script:WinnowProcessMap }

    $list = New-Object System.Collections.Generic.List[object]
    foreach ($p in (Get-Process -ErrorAction SilentlyContinue)) {
        $path = $null
        try { $path = $p.Path } catch { $path = $null }   # access denied on protected processes
        if ([string]::IsNullOrWhiteSpace($path)) { continue }
        $list.Add([pscustomobject]@{
            Name = $p.ProcessName
            Id   = $p.Id
            Path = (ConvertTo-WinnowFullPath $path)
        })
    }
    $script:WinnowProcessMap = $list
    return $list
}

function Reset-WinnowProcessMap {
    $script:WinnowProcessMap = $null
}

function Get-WinnowPathLock {
    <#
    .SYNOPSIS
    Returns processes whose executable lives inside $Path.

    .NOTES
    Wrap calls in @(): a single match comes back as a bare object, which has
    no .Count in Windows PowerShell 5.1.
    #>
    param([Parameter(Mandatory)][string]$Path)

    $canon = ConvertTo-WinnowFullPath $Path
    $hits = New-Object System.Collections.Generic.List[object]
    if (-not $canon) { return $hits }

    foreach ($p in (Get-WinnowProcessMap)) {
        if (Test-WinnowPathUnder -Path $p.Path -Root $canon) { $hits.Add($p) }
    }
    return $hits
}

function Test-WinnowProcessRunning {
    param([AllowEmptyCollection()][string[]]$Name = @())

    $running = New-Object System.Collections.Generic.List[string]
    if (-not $Name) { return $running }
    foreach ($n in $Name) {
        if ([string]::IsNullOrWhiteSpace($n)) { continue }
        $bare = $n -replace '\.exe$', ''
        $found = Get-Process -Name $bare -ErrorAction SilentlyContinue
        if ($found) { $running.Add($bare) }
    }
    return $running
}

function Get-WinnowUpdateInFlight {
    <#
    .SYNOPSIS
    Finds application folders that are mid-update; findings beneath them are
    held back for the run.

    .OUTPUTS
    A list of { Root, Evidence } describing subtrees that must not be touched.
    #>
    param([string[]]$SearchRoot)

    if (-not $SearchRoot -or $SearchRoot.Count -eq 0) {
        $SearchRoot = @()
        $l = Get-WinnowEnvRoot 'LOCALAPPDATA'
        if ($l) {
            $SearchRoot += $l
            $progs = Join-Path $l 'Programs'
            if (Test-WinnowPathExists $progs) { $SearchRoot += $progs }
        }
    }

    $markers = @('updating_version', '.updating', 'SquirrelSetup.log', 'installing')
    # Squirrel keeps its log after every update; only a fresh one means it runs.
    $logMarkers = @('SquirrelSetup.log')
    $found = New-Object System.Collections.Generic.List[object]

    # Update marker files
    foreach ($root in $SearchRoot) {
        foreach ($child in (Get-WinnowChildDirectory -Path $root)) {
            foreach ($m in $markers) {
                $mp = Join-Path $child.Path $m
                if (Test-WinnowPathExists -Path $mp) {
                    if ($logMarkers -contains $m) {
                        $written = [System.IO.File]::GetLastWriteTimeUtc((ConvertTo-WinnowLongPath $mp))
                        if (([datetime]::UtcNow - $written).TotalMinutes -gt 60) { continue }
                    }
                    $found.Add([pscustomobject]@{
                        Root     = $child.Path
                        Evidence = "update marker file '$m' present"
                    })
                    break
                }
            }
        }
    }

    # A running installer: its own folder, and any app folder its name matches
    foreach ($p in (Get-WinnowProcessMap)) {
        if ($p.Name -notmatch '(?i)(setup|install|updater|msiexec)') { continue }
        $dir = [System.IO.Path]::GetDirectoryName($p.Path)
        if ($dir) {
            $found.Add([pscustomobject]@{
                Root     = $dir
                Evidence = "installer process '$($p.Name)' (pid $($p.Id)) is running"
            })
        }
        foreach ($root in $SearchRoot) {
            foreach ($child in (Get-WinnowChildDirectory -Path $root)) {
                $token = $child.Name -replace '[^A-Za-z0-9]', ''
                if ($token.Length -lt 4) { continue }
                if ($p.Name -replace '[^A-Za-z0-9]', '' -match [regex]::Escape($token)) {
                    $found.Add([pscustomobject]@{
                        Root     = $child.Path
                        Evidence = "installer process '$($p.Name)' matches this application"
                    })
                }
            }
        }
    }

    # An installed VS Code update waits for a restart; its builds and the
    # installer it downloaded to Temp stay until then.
    foreach ($install in @(Get-WinnowVSCodeInstall)) {
        if (-not $install.Pending) { continue }
        $why = "$($install.Name) $($install.Pending.Version) is installed and waits for a restart"
        $found.Add([pscustomobject]@{ Root = $install.Path; Evidence = $why })
        $temp = Get-WinnowEnvRoot 'TEMP'
        if ($temp) {
            foreach ($t in (Get-WinnowChildDirectory -Path $temp)) {
                if ($t.Name -like 'vscode-*') { $found.Add([pscustomobject]@{ Root = $t.Path; Evidence = $why }) }
            }
        }
    }

    $seen = @{}
    $unique = New-Object System.Collections.Generic.List[object]
    foreach ($f in $found) {
        $k = $f.Root.ToLower()
        if ($seen.ContainsKey($k)) { continue }
        $seen[$k] = $true
        $unique.Add($f)
    }
    return $unique
}

function Get-WinnowHoldReason {
    <#
    .SYNOPSIS
    Why a path must not be touched right now, or $null: its app is mid-update,
    a program runs from inside it, or an app it needs closed is running.
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [AllowEmptyCollection()][string[]]$RequiresClosed = @(),
        [object[]]$InFlight = @()
    )

    foreach ($f in $InFlight) {
        if (Test-WinnowPathUnder -Path $Path -Root $f.Root) {
            return "an update is in flight for this application ($($f.Evidence))"
        }
    }
    $locks = @(Get-WinnowPathLock -Path $Path)
    if ($locks.Count -gt 0) {
        $names = ($locks | Select-Object -ExpandProperty Name -Unique) -join ', '
        return "in use: $names runs from inside it; close it and scan again"
    }
    $running = @(Test-WinnowProcessRunning -Name $RequiresClosed)
    if ($running.Count -gt 0) {
        return "$($running -join ', ') must be closed first"
    }
    return $null
}

function Test-WinnowTreeLocked {
    <#
    .SYNOPSIS
    Samples a tree for files held open by another process, by trying an
    exclusive open. Catches apps that run from elsewhere, such as Chrome.
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [int]$SampleSize = 6
    )

    $lp = ConvertTo-WinnowLongPath (ConvertTo-WinnowFullPath $Path)
    if (-not [System.IO.Directory]::Exists($lp)) { return $false }

    $checked = 0
    $stack = New-Object System.Collections.Generic.Stack[string]
    $stack.Push($lp)

    while ($stack.Count -gt 0 -and $checked -lt $SampleSize) {
        $dir = $stack.Pop()
        $di = $null
        try { $di = New-Object System.IO.DirectoryInfo($dir) } catch { continue }

        $files = $null
        try { $files = $di.GetFiles() } catch { $files = $null }
        if ($files) {
            foreach ($f in $files) {
                if ($checked -ge $SampleSize) { break }
                if (($f.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                $checked++
                $fs = $null
                try {
                    $fs = [System.IO.File]::Open($f.FullName, [System.IO.FileMode]::Open,
                            [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
                } catch [System.IO.IOException] {
                    return $true
                } catch {
                    # Access denied is not a lock.
                } finally {
                    if ($fs) { $fs.Close(); $fs.Dispose() }
                }
            }
        }

        try {
            foreach ($sub in $di.GetDirectories()) {
                if (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                $stack.Push($sub.FullName)
            }
        } catch { }
    }
    return $false
}

# Files that never belong in a cache. Patterns are '*.ext', 'prefix*' or an
# exact name; the walker matches them without wildcards in between.
$script:WinnowSecretPatterns = @('*.pem', '*.ppk', '*.pfx', '*.p12', '*.kdbx', '*.keytab',
    'id_rsa*', 'id_ed25519*', '.env', '.git-credentials', '.netrc')
$script:WinnowVirtualDiskPatterns = @('*.vhdx', '*.vhd', '*.vmdk', '*.vdi', '*.qcow2')
$script:WinnowDocumentPatterns = @('*.docx', '*.xlsx', '*.pptx', '*.pdf', '*.psd', '*.ai',
    '*.sketch', '*.fig', '*.mp4', '*.mov', '*.mkv', '*.sql', '*.bak', '*.pst', '*.dwg')

function Test-WinnowSentinel {
    <#
    .SYNOPSIS
    Looks for content that does not belong in a cache. Keys and virtual disks
    block removal; documents and media mean only the owner can judge it.

    .PARAMETER Walk
    A walk that covers Path. Without one, Path is walked here.
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [object]$Walk,
        [int]$DocumentThreshold = 3
    )

    $verdict = [pscustomobject]@{
        Blocked      = $false
        NeedsConfirm = $false
        Reason       = $null
        Samples      = @()
    }

    $canon = ConvertTo-WinnowFullPath $Path
    if (-not $canon) { return $verdict }

    $entry = $null
    if ($Walk) { $entry = $Walk.Find($canon) }
    if (-not $entry) {
        $Walk = [Winnow.SpaceWalker]::Walk((New-WinnowWalkOptions -Root $canon))
        if ($Walk.Folders.Count -gt 0) { $entry = $Walk.Folders[0] }
    }
    if (-not $entry) { return $verdict }

    if ($entry.BlockedFiles -gt 0) {
        $listed = @($Walk.BlockedUnder($canon))
        # Certificate bundles (certifi's cacert.pem) are public. In a folder its
        # tool marks as a cache, a .env came with a package as a template.
        $tagged = Test-WinnowCacheDirTag -Path $canon
        $real = @($listed | Where-Object {
            $name = [System.IO.Path]::GetFileName($_)
            if ($name -like '*.pem' -and -not (Test-WinnowPemPrivateKey -Path $_)) { return $false }
            if ($tagged -and $name -eq '.env') { return $false }
            return $true
        })
        # The walk lists a bounded number of paths; any it did not list count.
        if ($real.Count -gt 0 -or $listed.Count -lt $entry.BlockedFiles) {
            $names = @($real | ForEach-Object { [System.IO.Path]::GetFileName($_) } | Select-Object -Unique -First 3)
            $isDisk = $false
            foreach ($n in $names) {
                foreach ($vp in $script:WinnowVirtualDiskPatterns) { if ($n -like $vp) { $isDisk = $true } }
            }
            $verdict.Blocked = $true
            $verdict.Samples = $names
            if ($isDisk) { $verdict.Reason = 'holds a virtual disk' }
            else { $verdict.Reason = 'holds key or credential files' }
            return $verdict
        }
    }

    if ($entry.DocumentFiles -ge $DocumentThreshold) {
        $verdict.NeedsConfirm = $true
        $verdict.Reason = "holds $($entry.DocumentFiles) document or media files, unusual for a cache"
    }
    return $verdict
}

function Test-WinnowCacheDirTag {
    <#
    .SYNOPSIS
    True when a folder holds a CACHEDIR.TAG with the standard signature, the
    mark tools such as uv put on folders that hold only cache.
    https://bford.info/cachedir/
    #>
    param([Parameter(Mandatory)][string]$Path)

    $tag = ConvertTo-WinnowLongPath (Join-Path $Path 'CACHEDIR.TAG')
    $reader = $null
    try {
        $reader = New-Object System.IO.StreamReader($tag)
        return ($reader.ReadLine() -ceq 'Signature: 8a477f597d28d172789f06886806bc55')
    } catch {
        return $false
    } finally {
        if ($reader) { $reader.Dispose() }
    }
}

function Test-WinnowPemPrivateKey {
    <#
    .SYNOPSIS
    True when a .pem file holds a private key or cannot be read.
    #>
    param([Parameter(Mandatory)][string]$Path)

    try {
        $fi = New-Object System.IO.FileInfo($Path)
        if ($fi.Length -gt 4MB) { return $true }
        $text = [System.IO.File]::ReadAllText($Path)
        return ($text -match 'PRIVATE KEY')
    } catch {
        return $true
    }
}
