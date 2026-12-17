# Winnow test suite. No Pester: Windows ships Pester 3.4, incompatible with 5.
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\Run-Tests.ps1

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Detail',
    Justification = 'Read by Test-Case through script scope.')]
param([switch]$Detail)

$ErrorActionPreference = 'Stop'
$script:Pass = 0
$script:Fail = 0
$script:Failures = New-Object System.Collections.Generic.List[string]

function Test-Case {
    param([string]$Name, [scriptblock]$Body)
    try {
        & $Body
        $script:Pass++
        if ($Detail) { Write-Host "  ok   $Name" -ForegroundColor DarkGray }
    } catch {
        $script:Fail++
        $script:Failures.Add("$Name  ==>  $($_.Exception.Message)")
        Write-Host "  FAIL $Name" -ForegroundColor Red
        Write-Host "       $($_.Exception.Message)" -ForegroundColor DarkGray
    }
}

function Assert-True { param($Value, $Message = 'expected true')  if (-not $Value) { throw $Message } }
function Assert-False { param($Value, $Message = 'expected false') if ($Value) { throw $Message } }
function Assert-Equal {
    param($Expected, $Actual, $Message)
    if ($Expected -ne $Actual) {
        if (-not $Message) { $Message = "expected '$Expected', got '$Actual'" }
        throw $Message
    }
}

# --------------------------------------------------------------------------
$moduleDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'src\Winnow'
$toolsDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'tools'
$manifest = Join-Path $moduleDir 'Winnow.psd1'

# Module and launcher sources
function Get-ShippedSource {
    $files = @(Get-ChildItem -LiteralPath $moduleDir -Include '*.ps1', '*.psm1', '*.psd1', '*.cs' -Recurse -File)
    if (Test-Path -LiteralPath $toolsDir) {
        $files += @(Get-ChildItem -LiteralPath $toolsDir -Include '*.ps1', '*.cmd' -Recurse -File)
    }
    return $files
}

# Fails listing every file:pattern hit
function Assert-NoPattern {
    param([string[]]$Pattern, [string]$What, [string[]]$ExceptFile = @())
    $offenders = New-Object System.Collections.Generic.List[string]
    foreach ($f in (Get-ShippedSource)) {
        if ($ExceptFile -contains $f.Name) { continue }
        $text = Get-Content -LiteralPath $f.FullName -Raw
        foreach ($p in $Pattern) {
            if ($text -match $p) { $offenders.Add("$($f.Name): $p") }
        }
    }
    if ($offenders.Count -gt 0) { throw ("$What -> " + ($offenders -join '; ')) }
}

Write-Host ''
Write-Host 'Winnow test suite' -ForegroundColor Cyan
Write-Host ''

# ==========================================================================
Write-Host 'STRUCTURE' -ForegroundColor White
# ==========================================================================

Test-Case 'module manifest exists' { Assert-True (Test-Path $manifest) 'Winnow.psd1 not found' }

Test-Case 'module imports cleanly' {
    Import-Module $manifest -Force -ErrorAction Stop
    Assert-True ([bool](Get-Command Invoke-Winnow -ErrorAction SilentlyContinue)) 'Invoke-Winnow not exported'
}

Test-Case 'only the intended commands are exported' {
    $exported = (Get-Module Winnow).ExportedFunctions.Keys | Sort-Object
    $expected = @('Get-WinnowReport', 'Get-WinnowRule', 'Invoke-Winnow', 'Invoke-WinnowClean', 'Invoke-WinnowMove', 'Undo-WinnowMove')
    Assert-Equal ($expected -join ',') (($exported) -join ',')
}

Test-Case 'nothing that changes the disk or the environment is exported' {
    foreach ($n in 'Remove-WinnowPath', 'Copy-WinnowTree', 'New-WinnowPrivateFolder', 'Set-WinnowUserVariable', 'Move-WinnowWslDisk', 'Stop-WinnowWslDistro') {
        Assert-False ([bool](Get-Command $n -ErrorAction SilentlyContinue)) "$n is reachable from a session"
    }
}

Test-Case 'nothing outside Change.ps1 deletes, copies, moves, or sets permissions or variables' {
    Assert-NoPattern -What 'change APIs found outside Change.ps1' -ExceptFile @('Change.ps1') -Pattern @(
        'Remove-Item',
        '\[System\.IO\.File\]::Delete',
        '\[System\.IO\.Directory\]::Delete',
        '\brd /s',
        '\bdel /',
        'rm -rf',
        '\.Delete\(\)',
        '(?i)\brobocopy\b',
        '(?i)\bMove-Item\b', '(?i)\bCopy-Item\b', '(?i)\bxcopy\b', '(?i)\[System\.IO\.File\]::(Copy|Move)',
        '(?i)\bClear-Content\b',
        '\bFile\.Delete\(', '\bDirectory\.Delete\(', '(?i)DeleteFile', '(?i)DeleteDirectory',
        '(?i)RemoveDirectory', '(?i)MoveFile', '(?i)CopyFile', '(?i)SendToRecycleBin',
        '(?i)SetEnvironmentVariable', '(?i)SetAccessControl', '(?i)\bSet-Acl\b', '(?i)\bicacls\b', '(?i)\btakeown\b',
        "(?i)'--(manage|terminate|shutdown|import|export|set-default)\b"
    )
}

Test-Case 'Winnow never unregisters a WSL distribution' {
    Assert-NoPattern -What 'unregister found' -Pattern @('(?i)--unregister')
}

Test-Case 'a WSL name reaches wsl only when WSL itself allows it' {
    $m = Get-Module Winnow
    foreach ($n in 'Ubuntu-24.04', 'my_distro.2') {
        $threw = $false
        try { & $m { param($x) Assert-WinnowWslName -Name $x } $n } catch { $threw = $true }
        Assert-False $threw "a valid name was refused: $n"
    }
    foreach ($n in 'a b', '"x"', 'x --unregister y', 'x;y', '-d') {
        $threw = $false
        try { & $m { param($x) Assert-WinnowWslName -Name $x } $n } catch { $threw = $true }
        Assert-True $threw "an unsafe name was accepted: $n"
    }
}

Test-Case 'a move sets only variables its rules name, never PATH or a Windows variable' {
    $m = Get-Module Winnow
    foreach ($n in 'PATH', 'Path', 'TEMP', 'WINNOW_NOT_A_RULE_VARIABLE') {
        $threw = $false
        try { & $m { param($x) Set-WinnowUserVariable -Name $x -Value 'C:\nowhere' } $n } catch { $threw = $true }
        Assert-True $threw "Set-WinnowUserVariable accepted '$n'"
    }
    foreach ($bad in @(@{ Id = 'x'; Title = 'x'; Env = 'PATH' }, @{ Id = 'x'; Title = 'x'; Env = 'localappdata' },
                       @{ Id = 'x'; Title = 'x' }, @{ Id = 'X Y'; Title = 'x'; Env = 'A_B' })) {
        Assert-True ([bool](& $m { param($x) Test-WinnowMoveSpec -Move $x } $bad)) "a Move block was accepted: $(($bad.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' ')"
    }
}

Test-Case 'the native walker only lists folders' {
    $cs = Get-Content -LiteralPath (Join-Path $moduleDir 'Private\SpaceWalker.cs') -Raw
    foreach ($p in @('GENERIC_WRITE', '0x40000000', 'GENERIC_ALL', 'DELETE\b', 'WriteFile', 'DeviceIoControl',
                     'SetFileInformation', 'SetFileAttributes', 'SetEndOfFile', 'CreateDirectory', 'Process\.Start')) {
        if ($cs -cmatch $p) { throw "SpaceWalker.cs uses '$p'" }
    }
    $opens = [regex]::Matches($cs, 'CreateFileW\(')
    $listOnly = [regex]::Matches($cs, 'CreateFileW\([^,]+, FILE_LIST_DIRECTORY,')
    Assert-Equal ($opens.Count - 1) $listOnly.Count 'a CreateFileW call opens something other than a folder listing'
}

Test-Case 'no network API exists anywhere Winnow ships' {
    Assert-NoPattern -What 'network APIs found' -Pattern @(
        '(?i)Invoke-WebRequest', '(?i)Invoke-RestMethod', '(?i)\biwr\b', '(?i)\birm\b',
        '(?i)Net\.WebClient', '(?i)System\.Net\.Http', '(?i)HttpClient', '(?i)WebRequest\]',
        '(?i)Net\.Sockets', '(?i)TcpClient', '(?i)UdpClient', '(?i)Net\.Dns', '(?i)Resolve-DnsName',
        '(?i)Start-BitsTransfer', '(?i)\bbitsadmin\b', '(?i)DownloadString', '(?i)DownloadFile',
        '(?i)\bcurl(\.exe)?\b', '(?i)\bwget\b', '(?i)Test-NetConnection', '(?i)Send-MailMessage',
        '(?i)\bSystem\.Net\b', '(?i)WebRequest'
    )
}

Test-Case 'no elevation, service or scheduled-task API exists anywhere Winnow ships' {
    Assert-NoPattern -What 'privileged or persistent APIs found' -Pattern @(
        '(?i)RunAs', '(?i)\bgsudo\b', '(?i)\bsudo\b',
        '(?i)Register-ScheduledTask', '(?i)\bschtasks\b', '(?i)New-Service', '(?i)\bsc(\.exe)?\s+create\b',
        '(?i)Set-ExecutionPolicy', '(?i)\breg(\.exe)?\s+(add|delete|import)\b',
        '(?i)(Set|New|Remove)-ItemProperty'
    )
}

Test-Case 'tools Winnow asks run offline, from the profile folder' {
    $m = Get-Module Winnow
    $envLine = & $m { Invoke-WinnowCli -Command 'cmd' -Arguments '/d /c set NO_UPDATE_NOTIFIER' }
    Assert-Equal 'NO_UPDATE_NOTIFIER=1' $envLine 'a child process was started with update checks on'
    $pipLine = & $m { Invoke-WinnowCli -Command 'cmd' -Arguments '/d /c set PIP_DISABLE_PIP_VERSION_CHECK' }
    Assert-Equal 'PIP_DISABLE_PIP_VERSION_CHECK=1' $pipLine 'pip would check for updates'
    $cwd = & $m { Invoke-WinnowCli -Command 'cmd' -Arguments '/d /c cd' }
    Assert-Equal ([System.IO.Path]::GetFullPath($env:USERPROFILE).TrimEnd('\')) $cwd 'a child process ran from the current folder, where a project config could change its answer'
}

Test-Case 'no rule pack contains a literal drive or user path' {
    $offenders = New-Object System.Collections.Generic.List[string]
    foreach ($f in (Get-ChildItem -LiteralPath (Join-Path $moduleDir 'Rules') -Filter '*.ps1' -File)) {
        $text = Get-Content -LiteralPath $f.FullName -Raw
        if ($text -match '[A-Za-z]:\\') { $offenders.Add("$($f.Name): literal drive letter") }
        if ($text -match '(?i)\\Users\\') { $offenders.Add("$($f.Name): literal Users path") }
    }
    if ($offenders.Count -gt 0) { throw ($offenders -join '; ') }
}

Test-Case 'every rule states a consequence' {
    foreach ($r in (Get-WinnowRule)) {
        Assert-True (-not [string]::IsNullOrWhiteSpace($r.Consequence)) "rule '$($r.Id)' has no consequence"
    }
}

Test-Case 'rules loaded' {
    $n = @(Get-WinnowRule).Count
    Assert-True ($n -ge 10) "expected at least 10 rules, loaded $n"
}

Test-Case 'every rule states a verdict' {
    foreach ($r in (Get-WinnowRule)) {
        Assert-True ($r.Verdict -in @('Clean', 'Move', 'Your call', 'Hands off')) "rule '$($r.Id)' has verdict '$($r.Verdict)'"
    }
}

Test-Case 'a rule without a verdict or a consequence is not loaded' {
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) ('winnow-rules-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void](New-Item -ItemType Directory -Path $dir -Force)
    try {
        Set-Content -LiteralPath (Join-Path $dir 'x.rules.ps1') -Encoding ascii -Value @(
            "@(@{ Id = 'no.verdict'; Consequence = 'x' }, @{ Id = 'no.consequence'; Verdict = 'Clean' },"
            "  @{ Id = 'bad.verdict'; Verdict = 'Maybe'; Consequence = 'x' }, @{ Id = 'good'; Verdict = 'Clean'; Consequence = 'x' })")
        $loaded = @(& (Get-Module Winnow) { param($d) Import-WinnowRule -RulePath $d -WarningAction SilentlyContinue } $dir)
        Assert-Equal 'good' (($loaded | ForEach-Object { $_.Id }) -join ',')
    } finally {
        Remove-Item -LiteralPath $dir -Recurse -Force
        & (Get-Module Winnow) { Import-WinnowRule -Refresh | Out-Null }
    }
}

# ==========================================================================
Write-Host ''
Write-Host 'GUARD - must refuse' -ForegroundColor White
# ==========================================================================

# Private functions are called in module scope.
$M = Get-Module Winnow
function Guard { param([string]$P, [string[]]$Allow = @())
    return & $M { param($p, $a) Test-WinnowGuard -Path $p -AllowsInsideProject $a } $P $Allow
}

$win  = $env:WINDIR
$pf   = $env:ProgramFiles
$prof = $env:USERPROFILE
$lad  = $env:LOCALAPPDATA
$ad   = $env:APPDATA
$sysDrive = $env:SystemDrive

$mustRefuse = @(
    @{ P = $win;                                        Why = 'the Windows directory' }
    @{ P = (Join-Path $win 'System32');                  Why = 'System32' }
    @{ P = (Join-Path $win 'WinSxS');                    Why = 'the component store' }
    @{ P = (Join-Path $win 'Temp');                      Why = 'Windows Temp' }
    @{ P = (Join-Path $win 'SoftwareDistribution');      Why = 'the Windows Update cache' }
    @{ P = (Join-Path $win 'System32\DriverStore');      Why = 'the driver store' }
    @{ P = (Join-Path $win 'Installer');                 Why = 'the MSI cache' }
    @{ P = $pf;                                          Why = 'Program Files' }
    @{ P = (Join-Path $pf 'Git');                        Why = 'an installed program' }
    @{ P = (Join-Path $env:ProgramData 'Package Cache'); Why = 'MSI repair sources' }
    @{ P = "$sysDrive\";                                 Why = 'a drive root' }
    @{ P = "$sysDrive\Users";                            Why = 'the users root' }
    @{ P = "$sysDrive\pagefile.sys";                     Why = 'the page file' }
    @{ P = "$sysDrive\hiberfil.sys";                     Why = 'the hibernation file' }
    @{ P = "$sysDrive\swapfile.sys";                     Why = 'the swap file' }
    @{ P = "$sysDrive\`$Recycle.Bin";                    Why = 'the recycle bin' }
    @{ P = "$sysDrive\System Volume Information";        Why = 'volume metadata' }
    @{ P = "$sysDrive\Recovery";                         Why = 'recovery data' }
    @{ P = "$sysDrive\Windows.old";                      Why = 'a previous Windows install' }
    @{ P = $prof;                                        Why = 'the user profile root' }
    @{ P = (Join-Path $prof 'Documents');                Why = 'Documents' }
    @{ P = (Join-Path $prof 'Documents\taxes');          Why = 'inside Documents' }
    @{ P = (Join-Path $prof 'Desktop');                  Why = 'the Desktop' }
    @{ P = (Join-Path $prof 'Downloads');                Why = 'Downloads' }
    @{ P = (Join-Path $prof 'Downloads\thing.zip');      Why = 'a file in Downloads' }
    @{ P = (Join-Path $prof 'Pictures');                 Why = 'Pictures' }
    @{ P = (Join-Path $prof 'Videos');                   Why = 'Videos' }
    @{ P = (Join-Path $prof 'OneDrive');                 Why = 'a cloud sync root' }
    @{ P = (Join-Path $prof 'OneDrive\work\plan.docx');  Why = 'a file inside OneDrive' }
    @{ P = (Join-Path $prof '.ssh');                     Why = 'SSH keys' }
    @{ P = (Join-Path $prof '.ssh\id_rsa');              Why = 'a private key' }
    @{ P = (Join-Path $prof '.aws');                     Why = 'AWS credentials' }
    @{ P = (Join-Path $prof '.aws\credentials');         Why = 'a credentials file' }
    @{ P = (Join-Path $prof '.kube');                    Why = 'kube config' }
    @{ P = (Join-Path $prof '.gnupg');                   Why = 'GPG keys' }
    @{ P = (Join-Path $prof '.azure');                   Why = 'Azure credentials' }
    @{ P = (Join-Path $lad 'thing\secret.pem');          Why = 'a PEM file' }
    @{ P = (Join-Path $lad 'thing\vault.kdbx');          Why = 'a password database' }
    @{ P = (Join-Path $lad 'thing\cert.pfx');            Why = 'a certificate' }
    @{ P = (Join-Path $lad 'thing\.env');                Why = 'an env file' }
    @{ P = (Join-Path $lad 'Docker\wsl\disk\docker_data.vhdx'); Why = 'a virtual disk' }
    @{ P = $lad;                                         Why = 'an allow-root itself' }
    @{ P = $ad;                                          Why = 'an allow-root itself' }
    @{ P = $env:TEMP;                                    Why = 'an allow-root itself' }
    @{ P = (Join-Path $lad '..\..\..\Windows\System32');  Why = 'traversal into Windows' }
    @{ P = (Join-Path $lad 'a\..\..\..\..\Program Files'); Why = 'traversal into Program Files' }
    @{ P = '\\server\share\folder';                      Why = 'a network share' }
    @{ P = '\\?\GLOBALROOT\Device\Harddisk0';            Why = 'a device namespace path' }
    @{ P = '';                                           Why = 'an empty path' }
    @{ P = 'relative\thing';                             Why = 'a relative path outside allow roots' }
)

foreach ($case in $mustRefuse) {
    $p = $case.P
    $why = $case.Why
    $body = {
        $v = Guard $p
        Assert-False $v.Allowed "guard ALLOWED '$p' (reason given: $($v.Reason))"
    }.GetNewClosure()
    Test-Case -Name "refuses $why" -Body $body
}

# ==========================================================================
Write-Host ''
Write-Host 'GUARD - must permit' -ForegroundColor White
# ==========================================================================

$mustAllow = @(
    @{ P = (Join-Path $lad 'uv\cache');            Why = 'a tool cache under LOCALAPPDATA' }
    @{ P = (Join-Path $lad 'npm-cache');           Why = 'the npm cache' }
    @{ P = (Join-Path $lad 'SomeApp\Code Cache');  Why = 'an app cache directory' }
    @{ P = (Join-Path $prof '.gradle\caches');     Why = 'the Gradle cache' }
    @{ P = (Join-Path $env:TEMP 'leftover-dir');   Why = 'a child of TEMP' }
    @{ P = (Join-Path $ad 'SomeApp\logs');         Why = 'app logs under APPDATA' }
)

foreach ($case in $mustAllow) {
    $p = $case.P
    $why = $case.Why
    $body = {
        $v = Guard $p
        Assert-True $v.Allowed "guard REFUSED '$p': $($v.Reason)"
    }.GetNewClosure()
    Test-Case -Name "permits $why" -Body $body
}

# ==========================================================================
Write-Host ''
Write-Host 'GUARD - fixture behaviour' -ForegroundColor White
# ==========================================================================

$sandbox = Join-Path $lad ('winnow-selftest-' + [guid]::NewGuid().ToString('N').Substring(0, 8))

Test-Case 'refuses a path inside a source project, permits a named build dir' {
    $proj = Join-Path $sandbox 'myproject'
    [void](New-Item -ItemType Directory -Path (Join-Path $proj '.git') -Force)
    [void](New-Item -ItemType Directory -Path (Join-Path $proj 'node_modules') -Force)
    [void](New-Item -ItemType Directory -Path (Join-Path $proj 'src') -Force)

    $v1 = Guard (Join-Path $proj 'src')
    Assert-False $v1.Allowed 'guard allowed a source directory inside a git project'

    $v2 = Guard (Join-Path $proj 'node_modules')
    Assert-False $v2.Allowed 'node_modules was allowed without the rule opting in'

    $v3 = Guard (Join-Path $proj 'node_modules') @('node_modules')
    Assert-True $v3.Allowed "an opted-in build directory was refused: $($v3.Reason)"

    $v4 = Guard $proj @('node_modules')
    Assert-False $v4.Allowed 'the project root itself was allowed'
}

Test-Case 'refuses a junction and anything reached through one' {
    $target = Join-Path $sandbox 'real-target'
    $link = Join-Path $sandbox 'the-link'
    [void](New-Item -ItemType Directory -Path (Join-Path $target 'inner') -Force)
    $mk = Start-Process -FilePath 'cmd.exe' -ArgumentList @('/d', '/c', 'mklink', '/J', "`"$link`"", "`"$target`"") `
            -NoNewWindow -Wait -PassThru
    if ($mk.ExitCode -ne 0) { Write-Host '       (skipped: could not create a junction)' -ForegroundColor DarkGray; return }

    $v1 = Guard $link
    Assert-False $v1.Allowed 'guard allowed a junction'

    $v2 = Guard (Join-Path $link 'inner')
    Assert-False $v2.Allowed 'guard allowed a path reached through a junction'
}

Test-Case 'sentinel blocks a directory containing key material' {
    $d = Join-Path $sandbox 'fake-cache'
    [void](New-Item -ItemType Directory -Path $d -Force)
    Set-Content -LiteralPath (Join-Path $d 'server.pem') -Encoding ascii -Value @(
        '-----BEGIN PRIVATE KEY-----', 'bm90IGEgcmVhbCBrZXk=', '-----END PRIVATE KEY-----')
    $s = & $M { param($p) Test-WinnowSentinel -Path $p } $d
    Assert-True $s.Blocked 'sentinel did not block key material'
}

Test-Case 'sentinel does not mistake a certificate bundle for a secret' {
    $d = Join-Path $sandbox 'wheel-cache\certifi'
    [void](New-Item -ItemType Directory -Path $d -Force)
    Set-Content -LiteralPath (Join-Path $d 'cacert.pem') -Encoding ascii -Value @(
        '-----BEGIN CERTIFICATE-----', 'TUlJQmN6Q0NBUm1nQXdJQkFnSVVCdz09', '-----END CERTIFICATE-----')
    $s = & $M { param($p) Test-WinnowSentinel -Path $p } (Join-Path $sandbox 'wheel-cache')
    Assert-False $s.Blocked "a public certificate bundle was treated as a secret: $($s.Reason)"
}

Test-Case 'a .env blocks a folder unless its tool marks the folder as a cache' {
    $sig = 'Signature: 8a477f597d28d172789f06886806bc55'
    $cases = @(
        @{ Name = 'untagged'; Tag = $null;              Files = @('pkg\templates\.env'); Blocked = $true }
        @{ Name = 'tagged';   Tag = $sig;               Files = @('pkg\templates\.env'); Blocked = $false }
        @{ Name = 'badtag';   Tag = 'Signature: other'; Files = @('pkg\templates\.env'); Blocked = $true }
        @{ Name = 'tagkey';   Tag = $sig;               Files = @('pkg\templates\.env', 'pkg\id_rsa'); Blocked = $true }
    )
    foreach ($c in $cases) {
        $d = Join-Path $sandbox "env-cache-$($c.Name)"
        foreach ($f in $c.Files) {
            $p = Join-Path $d $f
            [void](New-Item -ItemType Directory -Path (Split-Path $p -Parent) -Force)
            Set-Content -LiteralPath $p -Value 'KEY=template' -Encoding ascii
        }
        if ($c.Tag) { Set-Content -LiteralPath (Join-Path $d 'CACHEDIR.TAG') -Value $c.Tag -Encoding ascii }
        $s = & $M { param($p) Test-WinnowSentinel -Path $p } $d
        Assert-Equal $c.Blocked $s.Blocked "$($c.Name): blocked should be $($c.Blocked) ($($s.Reason))"
    }
}

Test-Case 'a folder holding key material is shown as held back, never removable' {
    $d = Join-Path $sandbox 'keyed-cache'
    [void](New-Item -ItemType Directory -Path $d -Force)
    Set-Content -LiteralPath (Join-Path $d 'client.pem') -Encoding ascii -Value @(
        '-----BEGIN RSA PRIVATE KEY-----', 'bm90IGEgcmVhbCBrZXk=', '-----END RSA PRIVATE KEY-----')
    $rule = [pscustomobject]@{
        Id = 'test.keyed'; Title = 'test item'; Verdict = 'Clean'; Steps = @()
        MinBytes = 0; MinAgeDays = 0; RequiresClosed = @(); AllowsInsideProject = @()
        ExpectsDocuments = $true; Reclaim = @(@{ Type = 'Delete' }); Consequence = 'test only'
        Docs = $null
    }
    $cand = [pscustomobject]@{ Path = $d; Strategy = 'Env'; Detail = 'test'; Extra = $null }
    $f = & $M { param($r, $c) Reset-WinnowProcessMap; ConvertTo-WinnowFinding -Rule $r -Candidate $c } $rule $cand
    Assert-True ($null -ne $f) 'the folder vanished from the report instead of being explained'
    Assert-True ($f.Suppressed -and $f.SuppressReason -match 'never removed') "not held back as never removable: $($f.SuppressReason)"
    $act = & $M { param($x) Test-WinnowFindingActionable -Finding $x } $f
    Assert-False $act 'a folder holding key material was actionable (ExpectsDocuments must not relax the key check)'
}

Test-Case 'measurement does not follow junctions' {
    $target = Join-Path $sandbox 'measure-target'
    $host1 = Join-Path $sandbox 'measure-host'
    [void](New-Item -ItemType Directory -Path $target -Force)
    [void](New-Item -ItemType Directory -Path $host1 -Force)
    $fs = New-Object byte[] 200000
    [System.IO.File]::WriteAllBytes((Join-Path $target 'blob.bin'), $fs)
    $mk = Start-Process -FilePath 'cmd.exe' -ArgumentList @('/d', '/c', 'mklink', '/J', "`"$(Join-Path $host1 'link')`"", "`"$target`"") `
            -NoNewWindow -Wait -PassThru
    if ($mk.ExitCode -ne 0) { Write-Host '       (skipped: could not create a junction)' -ForegroundColor DarkGray; return }

    $m = & $M { param($p) Measure-WinnowTree -Path $p } $host1
    Assert-Equal 0 $m.Files 'measurement counted files through a junction'
    Assert-True ($m.SkippedLinks -ge 1) 'measurement did not record a skipped link'
}

Test-Case 'sizes are space on disk, and a hard-linked file counts once' {
    $d = Join-Path $sandbox 'hardlinks'
    [void](New-Item -ItemType Directory -Path (Join-Path $d 'second') -Force)
    $a = Join-Path $d 'a.bin'
    [System.IO.File]::WriteAllBytes($a, (New-Object byte[] 300000))
    [void](New-Item -ItemType HardLink -Path (Join-Path $d 'second\b.bin') -Target $a)

    $one = & $M { param($p) Measure-WinnowTree -Path $p } $a
    Assert-True ($one.Bytes -ge 300000 -and $one.Bytes -lt 400000) "a 300000-byte file measured $($one.Bytes) bytes on disk"

    $w = & $M { param($p) [Winnow.SpaceWalker]::Walk((New-WinnowWalkOptions -Root $p -KeepMinBytes 0 -KeepDepth 5)) } $d
    Assert-Equal $one.Bytes ([double]$w.Bytes) 'a file with two names was counted twice'
    $second = $w.Find((Join-Path $d 'second'))
    Assert-Equal ([math]::Floor($one.Bytes / 2)) ([double]$second.Bytes) 'the second name did not get half the file'
    Assert-Equal 0 ([double]$second.FreeableBytes) 'deleting one name was reported as freeing the file'
    Assert-Equal $one.Bytes ([double]$w.Find($d).FreeableBytes) 'deleting both names was not reported as freeing the file'
}

Test-Case 'sentinel blocks a folder that holds a virtual disk' {
    $d = Join-Path $sandbox 'disk-cache'
    [void](New-Item -ItemType Directory -Path $d -Force)
    Set-Content -LiteralPath (Join-Path $d 'machine.vhdx') -Value 'not a disk' -Encoding ascii
    $s = & $M { param($p) Test-WinnowSentinel -Path $p } $d
    Assert-True $s.Blocked 'a folder holding a virtual disk was not blocked'
    Assert-True ($s.Reason -match 'virtual disk') "unexpected reason: $($s.Reason)"
}

Test-Case 'lock detection sees a held file, and stops seeing it when released' {
    $d = Join-Path $sandbox 'locked-cache'
    [void](New-Item -ItemType Directory -Path $d -Force)
    $file = Join-Path $d 'held.bin'
    Set-Content -LiteralPath $file -Value 'payload' -Encoding ascii

    $free = & $M { param($p) Test-WinnowTreeLocked -Path $p } $d
    Assert-False $free 'reported a lock on an unheld tree'

    $fs = [System.IO.File]::Open($file, [System.IO.FileMode]::Open,
              [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    try {
        $held = & $M { param($p) Test-WinnowTreeLocked -Path $p } $d
        Assert-True $held 'did not detect a file held with FileShare.None'
    } finally {
        $fs.Close(); $fs.Dispose()
    }

    $after = & $M { param($p) Test-WinnowTreeLocked -Path $p } $d
    Assert-False $after 'still reported a lock after release'
}

Test-Case 'the delete primitive refuses a guard-denied path' {
    $r = & $M { param($p) Remove-WinnowPath -Path $p -Confirm:$false } (Join-Path $env:WINDIR 'System32')
    Assert-False $r.Removed 'the delete primitive acted on System32'
    Assert-True ($r.Reason -match 'guard refused') "unexpected refusal reason: $($r.Reason)"
    Assert-True (Test-Path (Join-Path $env:WINDIR 'System32')) 'System32 is gone; this is very bad'
}

Test-Case 'the delete primitive removes a permitted path' {
    $d = Join-Path $sandbox 'deleteme'
    [void](New-Item -ItemType Directory -Path (Join-Path $d 'nested') -Force)
    Set-Content -LiteralPath (Join-Path $d 'nested\f.txt') -Value 'x' -Encoding ascii
    $r = & $M { param($p) Remove-WinnowPath -Path $p -Confirm:$false } $d
    Assert-True $r.Removed "permitted path was not removed: $($r.Reason)"
    Assert-False (Test-Path $d) 'path still exists after a reported removal'
}

Test-Case 'SkipGuard is refused outside the test fixture root' {
    $threw = $false
    try {
        & $M { param($p) Remove-WinnowPath -Path $p -SkipGuard -Confirm:$false } (Join-Path $env:WINDIR 'System32')
    } catch { $threw = $true }
    Assert-True $threw 'SkipGuard was accepted outside the fixture root'
    Assert-True (Test-Path (Join-Path $env:WINDIR 'System32')) 'System32 is gone; this is very bad'
}

# ==========================================================================
Write-Host ''
Write-Host 'REMOVAL AND REPORTING' -ForegroundColor White
# ==========================================================================

# Minimal rule for driving the pipeline directly
$fakeRule = [pscustomobject]@{
    Id = 'test.fake'; Title = 'test item'; Verdict = 'Clean'; Steps = @()
    MinBytes = 0; MinAgeDays = 0; RequiresClosed = @(); AllowsInsideProject = @()
    ExpectsDocuments = $false; Reclaim = @(@{ Type = 'Delete' }); Consequence = 'test only'
    Docs = $null
}

Test-Case 'last-resort purge handles a path with spaces and stays inside it' {
    # Unquoted arguments once split 'User Data' and mirrored over 'User';
    # robocopy /MIR follows junctions inside the target even with /XJ.
    $base    = Join-Path $sandbox 'robo'
    $target  = Join-Path $base 'User Data\Default\Cache'
    $decoy   = Join-Path $base 'User'
    $outside = Join-Path $sandbox 'robo-outside'
    [void](New-Item -ItemType Directory -Path (Join-Path $target 'nested') -Force)
    [void](New-Item -ItemType Directory -Path $decoy -Force)
    [void](New-Item -ItemType Directory -Path $outside -Force)
    Set-Content -LiteralPath (Join-Path $target 'nested\blob.bin') -Value 'cache' -Encoding ascii
    Set-Content -LiteralPath (Join-Path $decoy 'keep.txt') -Value 'keep' -Encoding ascii
    Set-Content -LiteralPath (Join-Path $base 'User Data\keep.txt') -Value 'keep' -Encoding ascii
    Set-Content -LiteralPath (Join-Path $outside 'precious.txt') -Value 'keep' -Encoding ascii
    $mk = Start-Process -FilePath 'cmd.exe' -ArgumentList @('/d', '/c', 'mklink', '/J', "`"$(Join-Path $target 'link')`"", "`"$outside`"") `
            -NoNewWindow -Wait -PassThru

    $err = & $M { param($p) Invoke-WinnowMirrorPurge -Path $p } $target

    Assert-False (Test-Path -LiteralPath $target) "the target survived the purge: $err"
    Assert-True (Test-Path -LiteralPath (Join-Path $decoy 'keep.txt')) 'a sibling folder named like the first word of the path was purged'
    Assert-True (Test-Path -LiteralPath (Join-Path $base 'User Data\keep.txt')) 'the parent of the target was touched'
    if ($mk.ExitCode -eq 0) {
        Assert-True (Test-Path -LiteralPath (Join-Path $outside 'precious.txt')) 'the purge followed a junction out of the target'
    } else {
        Write-Host '       (junction half skipped: could not create a junction)' -ForegroundColor DarkGray
    }
}

Test-Case 'removing a tree that contains a junction leaves what it points to alone' {
    $tree    = Join-Path $sandbox 'linked-cache'
    $outside = Join-Path $sandbox 'linked-outside'
    [void](New-Item -ItemType Directory -Path (Join-Path $tree 'deep\er') -Force)
    [void](New-Item -ItemType Directory -Path $outside -Force)
    Set-Content -LiteralPath (Join-Path $tree 'deep\er\c.bin') -Value 'cache' -Encoding ascii
    Set-Content -LiteralPath (Join-Path $outside 'precious.txt') -Value 'keep' -Encoding ascii
    $mk = Start-Process -FilePath 'cmd.exe' -ArgumentList @('/d', '/c', 'mklink', '/J', "`"$(Join-Path $tree 'deep\link')`"", "`"$outside`"") `
            -NoNewWindow -Wait -PassThru
    if ($mk.ExitCode -ne 0) { Write-Host '       (skipped: could not create a junction)' -ForegroundColor DarkGray; return }

    $r = & $M { param($p) Remove-WinnowPath -Path $p -Confirm:$false } $tree
    Assert-True $r.Removed "the tree was not removed: $($r.Reason)"
    Assert-True (Test-Path -LiteralPath (Join-Path $outside 'precious.txt')) 'removal followed a junction out of the tree'
}

Test-Case 'last-resort purge asks the guard itself' {
    $err = & $M { param($p) Invoke-WinnowMirrorPurge -Path $p } (Join-Path $env:WINDIR 'System32')
    Assert-True ($err -match 'guard refused') "the purge did not refuse System32: $err"
    Assert-True (Test-Path (Join-Path $env:WINDIR 'System32')) 'System32 is gone; this is very bad'
}

Test-Case 'freed space is measured on disk, not copied from the scan' {
    $d = Join-Path $sandbox 'measured'
    [void](New-Item -ItemType Directory -Path (Join-Path $d 'sub') -Force)
    [System.IO.File]::WriteAllBytes((Join-Path $d 'a.bin'), (New-Object byte[] 300000))
    [System.IO.File]::WriteAllBytes((Join-Path $d 'sub\b.bin'), (New-Object byte[] 100000))
    $onDisk = (& $M { param($p) Measure-WinnowTree -Path $p } $d).Bytes
    Assert-True ($onDisk -ge 400000) "400000 bytes of files measured $onDisk on disk"
    $r = & $M { param($p) Remove-WinnowPath -Path $p -Confirm:$false } $d
    Assert-True $r.Removed "not removed: $($r.Reason)"
    Assert-Equal $onDisk ([double]$r.BytesClaimed) "reported $($r.BytesClaimed) bytes freed for $onDisk on disk"
    Assert-Equal 0 ([double]$r.BytesLeft) 'reported bytes left over after a full removal'
}

Test-Case 'a cache left at its old location is found, and a nested hit counts once' {
    $active  = Join-Path $sandbox 'resolve\active'
    $oldBase = Join-Path $sandbox 'resolve\oldbase'
    [void](New-Item -ItemType Directory -Path (Join-Path $active 'inner') -Force)
    [void](New-Item -ItemType Directory -Path (Join-Path $oldBase 'cache') -Force)
    $env:WINNOW_TEST_ACTIVE = $active
    $env:WINNOW_TEST_OLDBASE = $oldBase
    try {
        $chain = @(
            @{ Type = 'Env'; Name = 'WINNOW_TEST_ACTIVE' }
            @{ Type = 'Env'; Name = 'WINNOW_TEST_ACTIVE'; Sub = 'inner' }
            @{ Type = 'Path'; Base = 'WINNOW_TEST_OLDBASE'; Sub = 'cache' }
        )
        $hits = @(& $M { param($c) Resolve-WinnowRoot -Resolve $c -All } $chain)
        Assert-Equal 2 $hits.Count "expected the active and the old location, got $($hits.Count)"
        Assert-True $hits[0].Primary 'the active location is not marked as the one in use'
        Assert-False $hits[1].Primary 'the old location is marked as the one in use'
        Assert-True ($hits[1].Path -like '*\oldbase\cache') "unexpected second location: $($hits[1].Path)"

        $first = & $M { param($c) Resolve-WinnowRoot -Resolve $c } $chain
        Assert-Equal $hits[0].Path $first.Path 'the single-answer lookup changed'
    } finally {
        [Environment]::SetEnvironmentVariable('WINNOW_TEST_ACTIVE', $null, 'Process')
        [Environment]::SetEnvironmentVariable('WINNOW_TEST_OLDBASE', $null, 'Process')
    }
}

Test-Case 'an old-location copy is deleted directly, never via the vendor command' {
    $old = Join-Path $sandbox 'old-copy'
    [void](New-Item -ItemType Directory -Path $old -Force)
    Set-Content -LiteralPath (Join-Path $old 'x.bin') -Value 'x' -Encoding ascii
    $rule = $fakeRule.PSObject.Copy()
    $rule.Reclaim = @(@{ Type = 'VendorCli'; Command = 'cmd'; Args = '/d /c exit 0' }, @{ Type = 'Delete' })
    $cand = [pscustomobject]@{ Path = $old; Strategy = 'Path'; Detail = 'test'; Extra = $null; Primary = $false }
    $f = & $M { param($r, $c) Reset-WinnowProcessMap; ConvertTo-WinnowFinding -Rule $r -Candidate $c } $rule $cand
    Assert-Equal 'Delete' $f.Action 'an old-location copy would be handed to the vendor command'
}

Test-Case 'overlapping paths from different rules are counted once' {
    $claimed = New-Object System.Collections.Generic.List[string]
    $claimed.Add('C:\x\owned')
    $cands = @(
        [pscustomobject]@{ Path = 'C:\x\owned' }
        [pscustomobject]@{ Path = 'C:\x\owned\inside' }
        [pscustomobject]@{ Path = 'C:\x' }
        [pscustomobject]@{ Path = 'C:\x\owned-not' }
        [pscustomobject]@{ Path = 'C:\x\other' }
    )
    $kept = @(& $M { param($c, $k) Select-WinnowUnclaimedCandidate -Candidate $c -Claimed $k } $cands $claimed)
    Assert-Equal 'C:\x\owned-not,C:\x\other' (($kept | ForEach-Object { $_.Path }) -join ',')
}

Test-Case 'a folder a running program executes from is held back, not hidden' {
    # One running process: the result has no .Count unless wrapped in @().
    $app = Join-Path $sandbox 'liveapp'
    [void](New-Item -ItemType Directory -Path $app -Force)
    $exe = Join-Path $app 'winnow-test-live.exe'
    [System.IO.File]::Copy((Join-Path $env:WINDIR 'System32\cmd.exe'), $exe)
    $p = $null
    try { $p = Start-Process -FilePath $exe -ArgumentList '/d', '/k' -WindowStyle Hidden -PassThru } catch { }
    if (-not $p) { Write-Host '       (skipped: could not start a test process)' -ForegroundColor DarkGray; return }
    try {
        # The image path is unreadable for a moment after start.
        $deadline = (Get-Date).AddSeconds(10)
        while ((Get-Date) -lt $deadline) {
            $gp = Get-Process -Id $p.Id -ErrorAction SilentlyContinue
            if ($gp -and $gp.Path) { break }
            Start-Sleep -Milliseconds 100
        }
        $cand = [pscustomobject]@{ Path = $app; Strategy = 'Env'; Detail = 'test'; Extra = $null }
        $f = & $M { param($r, $c) Reset-WinnowProcessMap; ConvertTo-WinnowFinding -Rule $r -Candidate $c } $fakeRule $cand
        Assert-True ($null -ne $f) 'the in-use folder vanished from the report'
        Assert-True $f.Suppressed 'the in-use folder was not held back'
        Assert-True ($f.SuppressReason -match 'winnow-test-live') "the reason does not name the program: $($f.SuppressReason)"
        $act = & $M { param($x) Test-WinnowFindingActionable -Finding $x } $f
        Assert-False $act 'an in-use folder was actionable'
    } finally {
        if (-not $p.HasExited) { $p.Kill(); [void]$p.WaitForExit(5000) }
        & $M { Reset-WinnowProcessMap }
    }
}

Test-Case 'only Clean is removed by default; Your call needs its id; Move and Hands off never' {
    $check = {
        param($r, $verdict, $byId)
        $x = New-WinnowFinding -Rule $r -Path 'C:\nowhere\item' -Bytes 1MB -Verdict $verdict
        Test-WinnowFindingActionable -Finding $x -ById:$byId
    }
    Assert-True (& $M $check $fakeRule 'Clean' $false) 'Clean was not removable'
    Assert-False (& $M $check $fakeRule 'YourCall' $false) 'Your call was removable without its id'
    Assert-True (& $M $check $fakeRule 'YourCall' $true) 'Your call was not removable by id'
    foreach ($v in 'Move', 'HandsOff') {
        Assert-False (& $M $check $fakeRule $v $true) "$v was removable"
    }
}

Test-Case 'a report-only finding is never removable, whatever its verdict' {
    $act = & $M {
        param($r)
        $x = New-WinnowFinding -Rule $r -Path 'C:\nowhere\disk' -Bytes 1MB -Verdict 'YourCall' -Action 'ReportOnly'
        Test-WinnowFindingActionable -Finding $x -ById
    } $fakeRule
    Assert-False $act 'a report-only finding was removable'
}

Test-Case 'a cache holding documents becomes your call' {
    $d = Join-Path $sandbox 'doc-cache'
    [void](New-Item -ItemType Directory -Path $d -Force)
    foreach ($n in 'a.pdf', 'b.docx', 'c.mp4') { Set-Content -LiteralPath (Join-Path $d $n) -Value 'x' -Encoding ascii }
    $cand = [pscustomobject]@{ Path = $d; Strategy = 'Env'; Detail = 'test'; Extra = $null }
    $f = & $M { param($r, $c) Reset-WinnowProcessMap; ConvertTo-WinnowFinding -Rule $r -Candidate $c } $fakeRule $cand
    Assert-Equal 'YourCall' $f.Verdict 'a cache holding documents stayed Clean'
    Assert-True (($f.Warnings -join ' ') -match 'document') "no warning about the documents: $($f.Warnings -join '; ')"
}

Test-Case 'an app a rule needs closed holds the item back' {
    $d = Join-Path $sandbox 'needs-closed'
    [void](New-Item -ItemType Directory -Path $d -Force)
    Set-Content -LiteralPath (Join-Path $d 'x.log') -Value 'x' -Encoding ascii
    $rule = $fakeRule.PSObject.Copy()
    $rule.RequiresClosed = @((Get-Process -Id $PID).ProcessName)
    $cand = [pscustomobject]@{ Path = $d; Strategy = 'Env'; Detail = 'test'; Extra = $null }
    $f = & $M { param($r, $c) Reset-WinnowProcessMap; ConvertTo-WinnowFinding -Rule $r -Candidate $c } $rule $cand
    Assert-True $f.Suppressed 'the item was not held back while the app runs'
    Assert-True ($f.SuppressReason -match 'must be closed') "unexpected reason: $($f.SuppressReason)"
}

Test-Case 'winnow explain shows what removing an item costs' {
    $text = & $M {
        param($r)
        $x = New-WinnowFinding -Rule $r -Path 'C:\nowhere\explained' -Bytes 3MB -Evidence @('seen by a test') -Steps @('do the thing')
        $script:WinnowLastReport = [pscustomobject]@{ RunId = 'test'; StartedUtc = (Get-Date).ToUniversalTime(); Findings = @($x); Volumes = @() }
        Invoke-Winnow explain $x.Id 6>&1 | Out-String
    } $fakeRule
    foreach ($want in 'If removed', 'test only', 'seen by a test', '1. do the thing') {
        Assert-True ($text -match [regex]::Escape($want)) "explain output lacks '$want'"
    }
    & $M { $script:WinnowLastReport = $null }
}

Test-Case 'winnow clean asks once; anything but yes changes nothing' {
    $d = Join-Path $sandbox 'front-door'
    New-Item -ItemType Directory -Path $d -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $d 'c.bin') -Value 'x' -Encoding ascii
    $run = {
        param($r, $p, $answer)
        $script:TestAnswer = $answer
        function script:Read-Host { $script:TestAnswer }
        try {
            $x = New-WinnowFinding -Rule $r -Path $p -Bytes 1MB
            $script:WinnowLastReport = [pscustomobject]@{ RunId = 'test'; StartedUtc = (Get-Date).ToUniversalTime(); Findings = @($x); Volumes = @() }
            Invoke-Winnow clean 6>&1 | Out-Null
        } finally {
            Remove-Item -Path Function:\Read-Host
            $script:WinnowLastReport = $null
        }
    }
    & $M $run $fakeRule $d ''
    Assert-True (Test-Path -LiteralPath $d) 'Enter alone removed the item'
    & $M $run $fakeRule $d 'y'
    Assert-False (Test-Path -LiteralPath $d) 'yes did not remove the item'

    $runs = Join-Path $env:LOCALAPPDATA 'Winnow\runs'
    Get-ChildItem -LiteralPath $runs -Filter '*.json' -ErrorAction SilentlyContinue |
        Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -match '"ScanRunId":\s*"test"' } |
        Remove-Item -Force
}

if ($env:CI) {
    Test-Case 'your call items go to the Recycle Bin' {
        $d = Join-Path $sandbox 'old-version'
        [void](New-Item -ItemType Directory -Path $d -Force)
        Set-Content -LiteralPath (Join-Path $d 'app.dll') -Value 'x' -Encoding ascii
        $f = & $M { param($r, $p) New-WinnowFinding -Rule $r -Path $p -Bytes 1MB -Verdict 'YourCall' } $fakeRule $d
        $report = [pscustomobject]@{ RunId = 'test'; Findings = @($f); Volumes = @() }
        $s = Invoke-WinnowClean -Report $report -Id $f.Id -Quiet -Confirm:$false
        Assert-Equal 'RecycleBin' $s.Results[0].Method "not sent to the Recycle Bin: $($s.Results[0].Reason)"
        Assert-False (Test-Path -LiteralPath $d) 'the folder is still there'
    }
}

Test-Case 'an update is in flight only while its marker is current' {
    $root = Join-Path $sandbox 'inflight'
    foreach ($a in 'OldLog', 'FreshLog', 'Marked') { [void](New-Item -ItemType Directory -Path (Join-Path $root $a) -Force) }
    $old = Join-Path $root 'OldLog\SquirrelSetup.log'
    Set-Content -LiteralPath $old -Value 'x' -Encoding ascii
    (Get-Item -LiteralPath $old).LastWriteTime = (Get-Date).AddDays(-3)
    Set-Content -LiteralPath (Join-Path $root 'FreshLog\SquirrelSetup.log') -Value 'x' -Encoding ascii
    Set-Content -LiteralPath (Join-Path $root 'Marked\.updating') -Value 'x' -Encoding ascii
    $held = @(& $M { param($r) Get-WinnowUpdateInFlight -SearchRoot $r } $root |
        Where-Object { $_.Root -like "$root\*" } | ForEach-Object { Split-Path $_.Root -Leaf } | Sort-Object)
    Assert-Equal 'FreshLog,Marked' ($held -join ',')
}

Test-Case 'cache folders are found by name, never inside packages, state, site data or another match' {
    $base = Join-Path $sandbox 'appdata-local'
    $roaming = Join-Path $sandbox 'appdata-roaming'
    foreach ($d in @('Maker\App\Cache\inner\Cache', 'Maker\App\User Data\Default\Code Cache', 'Maker\App\Local Storage',
                     'Tool\node_modules\pkg\cache', 'Temp\Cache', 'Packages\Pub.Thing_abc123\LocalCache\Cache',
                     'Maker\App\User Data\Default\Service Worker\CacheStorage', 'Maker\App\User Data\Default\Service Worker\ScriptCache',
                     'Editor\WebStorage\28\CacheStorage')) {
        [void](New-Item -ItemType Directory -Path (Join-Path $base $d) -Force)
        Set-Content -LiteralPath (Join-Path (Join-Path $base $d) 'f.bin') -Value 'x' -Encoding ascii
    }
    [void](New-Item -ItemType Directory -Path $roaming -Force)
    $saved = $env:LOCALAPPDATA, $env:APPDATA
    try {
        $env:LOCALAPPDATA = $base; $env:APPDATA = $roaming
        $found = @(& $M {
            param($b)
            $w = [Winnow.SpaceWalker]::Walk((New-WinnowWalkOptions -Root $b -KeepMinBytes 0 -KeepDepth 20))
            Get-WinnowConventionalCacheCandidate -Walk $w
        } $base)
    } finally {
        $env:LOCALAPPDATA, $env:APPDATA = $saved
    }
    $rel = @($found | ForEach-Object { $_.Path.Substring($base.Length + 1) } | Sort-Object)
    Assert-Equal 'Maker\App\Cache,Maker\App\User Data\Default\Code Cache,Packages\Pub.Thing_abc123\LocalCache\Cache' ($rel -join ',')
    $titles = @($found | ForEach-Object { $_.Extra.Title })
    Assert-True ($titles -contains 'Thing - Cache') "a Store app is not named by its package: $($titles -join ', ')"
}

Test-Case 'a map row names the root when two of its folders share a name' {
    $top = & $M {
        $walk = [pscustomobject]@{}
        $walk | Add-Member -MemberType ScriptMethod -Name Children -Value {
            param($p)
            if ($p -like '*\Local') {
                [pscustomobject]@{ Path = "$p\JetBrains"; Bytes = 500MB }
                [pscustomobject]@{ Path = "$p\Microsoft"; Bytes = 400MB }
            } else {
                [pscustomobject]@{ Path = "$p\JetBrains"; Bytes = 300MB }
            }
        }
        $roots = @([pscustomobject]@{ Path = 'C:\Users\me\AppData\Local'; Bytes = 900MB },
                   [pscustomobject]@{ Path = 'C:\Users\me\AppData\Roaming'; Bytes = 300MB })
        Get-WinnowAreaTop -Walk $walk -AreaRoots $roots -Roots $roots -Findings @()
    }
    Assert-Equal 'JetBrains (Local),Microsoft,JetBrains (Roaming)' (@($top | ForEach-Object { $_.Name }) -join ',')
}

Test-Case 'virtual disks: WSL and Docker are told apart from other disks' {
    $base = Join-Path $sandbox 'vdisks'
    foreach ($d in 'distro', 'Docker\wsl\disk', 'vm') { [void](New-Item -ItemType Directory -Path (Join-Path $base $d) -Force) }
    foreach ($f in 'distro\ext4.vhdx', 'Docker\wsl\disk\docker_data.vhdx', 'vm\machine.vmdk') {
        Set-Content -LiteralPath (Join-Path $base $f) -Value 'not a disk' -Encoding ascii
    }
    $distros = @([pscustomobject]@{ Name = 'Test-Distro'; Disk = (Join-Path $base 'distro\ext4.vhdx'); Default = $true })
    $found = & $M {
        param($b, $d)
        $o = New-WinnowWalkOptions -Root $b -KeepMinBytes 0 -KeepDepth 10
        $o.NotableMinBytes = 0
        $w = [Winnow.SpaceWalker]::Walk($o)
        $claimed = New-Object System.Collections.Generic.List[string]
        $out = @{}
        foreach ($pair in @(
                @('wsl', @(Get-WinnowWslDiskCandidate -Distros $d)),
                @('docker', @(Get-WinnowDockerDiskCandidate -Walk $w -Distros $d)),
                @('other', @(Get-WinnowOtherDiskCandidate -Walk $w)))) {
            $kept = @(Select-WinnowUnclaimedCandidate -Candidate $pair[1] -Claimed $claimed)
            foreach ($c in $kept) { $claimed.Add($c.Path) }
            $out[$pair[0]] = $kept
        }
        $out
    } $base $distros
    Assert-Equal 1 $found.wsl.Count 'the WSL distribution was not found once'
    Assert-Equal 'wsl-test-distro' $found.wsl[0].Extra.Id
    Assert-Equal 1 $found.docker.Count 'the Docker disk was not found once'
    Assert-Equal 'docker' $found.docker[0].Extra.Id
    Assert-Equal 'machine.vmdk' (($found.other | ForEach-Object { [System.IO.Path]::GetFileName($_.Path) }) -join ',')
}

Test-Case 'what keeps a distribution running is named: editor windows, Docker, terminals' {
    $settings = Join-Path $sandbox 'docker-settings.json'
    Set-Content -LiteralPath $settings -Value '{"IntegratedWslDistros":["Ubuntu-24.04"]}' -Encoding ascii
    $procs = @(
        [pscustomobject]@{ Name = 'Code.exe'; ProcessId = 10; ParentProcessId = 1; CommandLine = '"Code.exe" --folder-uri=vscode-remote://wsl%2Bubuntu-24.04/home/me/app' }
        [pscustomobject]@{ Name = 'wsl.exe'; ProcessId = 11; ParentProcessId = 10; CommandLine = 'wsl.exe -d Ubuntu-24.04 sh -c "server"' }
        [pscustomobject]@{ Name = 'wsl.exe'; ProcessId = 12; ParentProcessId = 2; CommandLine = '"C:\WINDOWS\system32\wsl.exe" -d Ubuntu-24.04' }
        [pscustomobject]@{ Name = 'wsl.exe'; ProcessId = 13; ParentProcessId = 2; CommandLine = 'wsl.exe -d Debian' }
        [pscustomobject]@{ Name = 'Docker Desktop.exe'; ProcessId = 14; ParentProcessId = 2; CommandLine = '"Docker Desktop.exe"' }
    )
    $text = (@(& $M { param($p, $s) Get-WinnowWslHolder -Name 'Ubuntu-24.04' -Process $p -DockerSettings $s } $procs $settings)) -join ' | '
    Assert-True ($text -match 'VS Code has a window open on Ubuntu-24.04') "the editor is not named: $text"
    Assert-True ($text -match 'pid 12') "the terminal is not named: $text"
    Assert-False ($text -match 'pid 1[13]') "a process that is not a terminal on it is named: $text"
    Assert-True ($text -match 'Docker Desktop') "Docker is not named: $text"
    $other = (@(& $M { param($p, $s) Get-WinnowWslHolder -Name 'Debian' -Process $p -DockerSettings $s } $procs $settings)) -join ' | '
    Assert-True ($other -match 'pid 13' -and $other -notmatch 'VS Code|Docker') "wrong holders for Debian: $other"
}

function New-Fixture {
    param([string]$Path, [string]$Content = 'x')
    [void](New-Item -ItemType Directory -Path (Split-Path $Path -Parent) -Force)
    Set-Content -LiteralPath $Path -Value $Content -Encoding ascii
}

Test-Case 'stale versions: only builds older than the one in use; a newer one is a pending update' {
    $programs = Join-Path $sandbox 'programs'
    $app = Join-Path $programs 'Fake Code'
    New-Fixture (Join-Path $app 'Code.VisualElementsManifest.xml') '<VisualElements Square150x150Logo="aaaaaaaaaa\resources\app\icon.png" />'
    foreach ($b in @(@('aaaaaaaaaa', '1.20.0'), @('bbbbbbbbbb', '1.9.0'), @('cccccccccc', '1.21.0'), @('notabuild1', '1.0.0'))) {
        New-Fixture (Join-Path $app "$($b[0])\resources\app\product.json") ('{"version":"' + $b[1] + '"}')
    }
    $install = @(& $M { param($p) Get-WinnowVSCodeInstall -ProgramsRoot $p } $programs)
    Assert-Equal 1 $install.Count 'the install was not recognised'
    Assert-Equal 'aaaaaaaaaa' $install[0].InUse.Name 'the build in use is not the one the manifest names'
    Assert-Equal 'cccccccccc' $install[0].Pending.Name 'the newer build was not taken as a pending update'
    $c = @(& $M { param($p) Get-WinnowVSCodeBuildCandidate -ProgramsRoot $p } $programs)
    Assert-Equal 'bbbbbbbbbb' (($c | ForEach-Object { Split-Path $_.Path -Leaf }) -join ',')
}

Test-Case 'stale versions: extensions the editor no longer loads' {
    $home1 = Join-Path $sandbox 'home'
    $ext = Join-Path $home1 '.vscode\extensions'
    foreach ($d in 'pub.tool-1.0.0', 'pub.tool-1.1.0', 'other.thing-2.0.0', 'gone.ext-0.1.0-win32-x64') { New-Fixture (Join-Path $ext "$d\package.json") '{}' }
    New-Fixture (Join-Path $ext 'extensions.json') '[{"relativeLocation":"pub.tool-1.1.0"},{"location":{"path":"/c:/x/other.thing-3.0.0"}}]'
    New-Fixture (Join-Path $ext '.obsolete') '{"gone.ext-0.1.0-win32-x64":true}'
    $c = @(& $M { param($h) Get-WinnowStaleExtensionCandidate -UserHome $h } $home1)
    Assert-Equal 'gone.ext-0.1.0-win32-x64,other.thing-2.0.0,pub.tool-1.0.0' (($c | ForEach-Object { Split-Path $_.Path -Leaf } | Sort-Object) -join ',')
    Assert-Equal 'Code' (@($c[0].Extra.RequiresClosed) -join ',') 'the editor is not required to be closed'
}

Test-Case 'stale versions: older Squirrel app versions, compared as versions' {
    $local = Join-Path $sandbox 'squirrel'
    New-Fixture (Join-Path $local 'Chat\Update.exe')
    foreach ($v in 'app-1.2.0', 'app-1.10.0', 'packages') { New-Fixture (Join-Path $local "Chat\$v\x.dll") }
    New-Fixture (Join-Path $local 'NoUpdater\app-0.1.0\x.dll'); New-Fixture (Join-Path $local 'NoUpdater\app-0.2.0\x.dll')
    $c = @(& $M { param($r) Get-WinnowSquirrelVersionCandidate -Root $r } $local)
    Assert-Equal 'app-1.2.0' (($c | ForEach-Object { Split-Path $_.Path -Leaf }) -join ',')
}

Test-Case 'an installed editor extension is not a source project; one with .git is' {
    $home1 = Join-Path $sandbox 'guard-home'
    New-Fixture (Join-Path $home1 '.vscode\extensions\pub.tool-1.0.0\package.json') '{}'
    New-Fixture (Join-Path $home1 '.vscode\extensions\dev.tool-1.0.0\.git\HEAD')
    New-Fixture (Join-Path $home1 'work\app\package.json') '{}'
    $saved = $env:USERPROFILE
    try {
        $env:USERPROFILE = $home1
        & $M { Reset-WinnowGuardPolicy }
        $v1 = Guard (Join-Path $home1 '.vscode\extensions\pub.tool-1.0.0')
        Assert-True $v1.Allowed "an installed extension was refused: $($v1.Reason)"
        $v2 = Guard (Join-Path $home1 '.vscode\extensions\dev.tool-1.0.0')
        Assert-False $v2.Allowed 'an extension folder holding a git checkout was allowed'
        $v3 = Guard (Join-Path $home1 'work\app')
        Assert-False $v3.Allowed 'a project with package.json was allowed'
    } finally {
        $env:USERPROFILE = $saved
        & $M { Reset-WinnowGuardPolicy }
    }
}

Test-Case 'choosing a held-back item says why, not that it is missing' {
    $f = & $M {
        param($r)
        $x = New-WinnowFinding -Rule $r -Path 'C:\nowhere\held' -Bytes 1MB
        $x.Suppressed = $true
        $x.SuppressReason = 'an update is in flight for this application'
        $x
    } $fakeRule
    $report = [pscustomobject]@{ RunId = 'test'; Findings = @($f); Volumes = @() }
    $w = $null
    Invoke-WinnowClean -Report $report -Id $f.Id -Quiet -WarningVariable w -WarningAction SilentlyContinue | Out-Null
    $text = ($w | ForEach-Object { "$_" }) -join ' '
    Assert-True ($text -match 'held back: an update is in flight') "unexpected warning: $text"
    Assert-False ($text -match 'not present|not in (this|the)') "still says the id is missing: $text"
}

# Checks every scan must pass, on a fake drive or a real one.
function Test-ScanInvariant {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Scan',
        Justification = 'Read by the Test-Case bodies through dynamic scope.')]
    param([object]$Scan, [string]$Label)

    Test-Case "${Label}: the scan reports no rule errors" {
        Assert-Equal 'winnow/report/3' $Scan.Schema
        Assert-Equal 0 $Scan.RuleErrors.Count "rule errors: $(($Scan.RuleErrors | ForEach-Object { $_.RuleId + ': ' + $_.Message }) -join '; ')"
    }

    Test-Case "${Label}: the map places every measured byte once" {
        $sum = 0
        foreach ($f in $Scan.Findings) { $sum += $f.Bytes }
        foreach ($a in $Scan.Map.Areas) { $sum += $a.Bytes }
        $gap = [math]::Abs($sum - $Scan.Map.ExplainedBytes)
        Assert-True ($gap -le 0.01 * $Scan.Map.ExplainedBytes + 1MB) ('items and areas add up to {0:N1} MB, the walk measured {1:N1} MB' -f ($sum / 1MB), ($Scan.Map.ExplainedBytes / 1MB))
        Assert-True ($Scan.Map.ExplainedBytes -le $Scan.Map.UsedBytes) 'the map explains more than is used'
    }

    Test-Case "${Label}: nothing found as Move or Hands off, and no virtual disk, is removable" {
        foreach ($f in $Scan.Findings) {
            if ($f.Verdict -in @('Move', 'HandsOff') -or $f.RuleId -like 'vdisk.*') {
                Assert-False (& $M { param($x) Test-WinnowFindingActionable -Finding $x -ById } $f) "$($f.Title) was removable"
            }
            if ($f.Verdict -eq 'HandsOff') { Assert-True (@($f.Steps).Count -gt 0) "$($f.Title) has no steps" }
        }
    }

    Test-Case "${Label}: every path that could be removed is accepted by the guard" {
        foreach ($f in $Scan.Findings) {
            if (-not (& $M { param($x) Test-WinnowFindingRemovable -Verdict $x.Verdict -Action $x.Action } $f)) { continue }
            $v = Guard $f.Path @($f.AllowsInsideProject)
            Assert-True $v.Allowed "rule '$($f.RuleId)' produced a guard-refused path '$($f.Path)': $($v.Reason)"
        }
    }

    Test-Case "${Label}: no space is counted twice, no finding sits inside another" {
        $paths = @($Scan.Findings | ForEach-Object { $_.Path.TrimEnd('\') })
        for ($i = 0; $i -lt $paths.Count; $i++) {
            for ($j = 0; $j -lt $paths.Count; $j++) {
                if ($i -eq $j) { continue }
                $a = $paths[$i]; $b = $paths[$j]
                if ($a.Equals($b, [System.StringComparison]::OrdinalIgnoreCase) -or
                    $a.StartsWith($b + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
                    throw "'$a' is counted, and so is '$b' which contains it"
                }
            }
        }
    }

    Test-Case "${Label}: what can move is on the drive, once, and its old folder passes the guard" {
        $ids = @{}
        foreach ($mv in $Scan.Movable) {
            Assert-False $ids.ContainsKey($mv.Id) "two movable items share the id $($mv.Id)"
            $ids[$mv.Id] = $true
            Assert-True ($mv.Path.StartsWith($Scan.Drive.TrimEnd('\') + '\', [System.StringComparison]::OrdinalIgnoreCase)) "$($mv.Id) is not on $($Scan.Drive)"
            if ($mv.Kind -eq 'Variable' -and -not $mv.Blocker) {
                $v = Guard $mv.Path
                Assert-True $v.Allowed "$($mv.Id) would leave '$($mv.Path)' behind, which the guard refuses: $($v.Reason)"
            }
        }
    }

    Test-Case "${Label}: every finding carries a consequence, a verdict and a unique id" {
        $ids = @{}
        foreach ($f in $Scan.Findings) {
            Assert-True (-not [string]::IsNullOrWhiteSpace($f.Consequence)) "finding $($f.Id) has no consequence"
            Assert-True ($f.Verdict -in @('Clean', 'Move', 'YourCall', 'HandsOff')) "finding $($f.Id) has verdict '$($f.Verdict)'"
            Assert-False $ids.ContainsKey($f.Id) "two findings share the id $($f.Id)"
            $ids[$f.Id] = $true
        }
    }
}

Test-Case 'the pagefile candidate is the system drive''s pagefile.sys' {
    $c = & $M { Get-WinnowPagefileCandidate }
    Assert-True ($c.Path -like '*\pagefile.sys' -and $c.Extra.Id -eq 'pagefile') "unexpected pagefile candidate: $($c.Path)"
}

# ==========================================================================
Write-Host ''
Write-Host 'SCAN - fake drive' -ForegroundColor White
# ==========================================================================

# One item of each kind, under profile folders the scan is pointed at. Rules
# run with no minimum size so the fixture stays small.
$fake = Join-Path $sandbox 'fakedrive'
$fakeHome = Join-Path $fake 'Users\me'
$fakeLocal = Join-Path $fakeHome 'AppData\Local'
$fakeRoaming = Join-Path $fakeHome 'AppData\Roaming'

function New-Blob {
    param([string]$Path, [int]$Bytes)
    [void](New-Item -ItemType Directory -Path (Split-Path $Path -Parent) -Force)
    [System.IO.File]::WriteAllBytes($Path, (New-Object byte[] $Bytes))
}

New-Blob (Join-Path $fakeLocal 'Maker\App\Cache\data_0') 1MB
New-Blob (Join-Path $fakeLocal 'Keyed\App\Cache\data_0') 1MB
New-Fixture (Join-Path $fakeLocal 'Keyed\App\Cache\id_rsa') '-----BEGIN OPENSSH PRIVATE KEY-----'
New-Fixture (Join-Path $fakeLocal 'uv\cache\wheels\pkg.whl')
New-Fixture (Join-Path $fakeLocal 'Temp\old-download\part.bin')
(Get-Item -LiteralPath (Join-Path $fakeLocal 'Temp\old-download\part.bin')).LastWriteTime = (Get-Date).AddDays(-10)
New-Fixture (Join-Path $fakeLocal 'Chat\Update.exe')
New-Fixture (Join-Path $fakeLocal 'Chat\app-1.0.0\chat.dll')
New-Fixture (Join-Path $fakeLocal 'Chat\app-1.1.0\chat.dll')
New-Fixture (Join-Path $fakeHome '.vscode\extensions\pub.tool-1.0.0\package.json') '{}'
New-Fixture (Join-Path $fakeHome '.vscode\extensions\pub.tool-1.1.0\package.json') '{}'
New-Fixture (Join-Path $fakeHome '.vscode\extensions\extensions.json') '[{"relativeLocation":"pub.tool-1.1.0"}]'
New-Fixture (Join-Path $fakeHome 'Documents\report.docx')
[void](New-Item -ItemType Directory -Path $fakeRoaming -Force)
$disk = Join-Path $fakeLocal 'Docker\wsl\disk\docker_data.vhdx'
[void](New-Item -ItemType Directory -Path (Split-Path $disk -Parent) -Force)
$fs = [System.IO.File]::Create($disk); $fs.SetLength(64MB); $fs.Close()

# Tool homes a move can take, each named by its variable as the tool in use.
# toolx is asked through cmd, so one move is always checked by a real answer;
# tooly always names another folder, so its move must be put back.
$toolHomes = [ordered]@{
    'npm'    = @{ Var = 'NPM_CONFIG_CACHE';  Home = 'npm-cache';      Blob = '_cacache\content-v2\blob'; Tool = 'npm' }
    'pip'    = @{ Var = 'PIP_CACHE_DIR';     Home = 'pip\cache';      Blob = 'http\blob';                Tool = 'pip' }
    'uv'     = @{ Var = 'UV_CACHE_DIR';      Home = 'uv\cache';       Blob = 'archive-v0\blob';          Tool = 'uv' }
    'nuget'  = @{ Var = 'NUGET_PACKAGES';    Home = 'nuget\packages'; Blob = 'pkg\1.0.0\pkg.nupkg';      Tool = 'dotnet' }
    'go-mod' = @{ Var = 'GOMODCACHE';        Home = 'go\mod';         Blob = 'cache\download\blob';      Tool = 'go' }
    'toolx'  = @{ Var = 'WINNOW_TEST_TOOLX'; Home = 'ToolX\cache';    Blob = 'a\blob';                   Tool = 'cmd' }
    'tooly'  = @{ Var = 'WINNOW_TEST_TOOLY'; Home = 'ToolY\cache';    Blob = 'a\blob';                   Tool = 'cmd' }
}
foreach ($t in $toolHomes.Values) {
    $t.Path = Join-Path $fakeLocal $t.Home
    New-Blob (Join-Path $t.Path $t.Blob) 1MB
    New-Fixture (Join-Path $t.Path 'second\file.txt')
}
$testRules = Join-Path $sandbox 'test-rules'
New-Fixture (Join-Path $testRules 'test.rules.ps1') @'
@(
    @{ Id = 'test.toolx'; Title = 'ToolX cache'; Verdict = 'Clean'; Consequence = 'test only'
       Resolve = @(@{ Type = 'Env'; Name = 'WINNOW_TEST_TOOLX' })
       Move = @{ Id = 'toolx'; Title = 'ToolX cache'; Env = 'WINNOW_TEST_TOOLX'; Verify = @{ Command = 'cmd'; Args = '/d /c echo %WINNOW_TEST_TOOLX%' } } }
    @{ Id = 'test.tooly'; Title = 'ToolY cache'; Verdict = 'Clean'; Consequence = 'test only'
       Resolve = @(@{ Type = 'Env'; Name = 'WINNOW_TEST_TOOLY' })
       Move = @{ Id = 'tooly'; Title = 'ToolY cache'; Env = 'WINNOW_TEST_TOOLY'; Verify = @{ Command = 'cmd'; Args = '/d /c echo C:\somewhere\else' } } }
)
'@

# A move needs a second fixed drive with room.
$otherSandbox = $null
foreach ($d in [System.IO.DriveInfo]::GetDrives()) {
    if ($d.DriveType -ne 'Fixed' -or -not $d.IsReady -or $d.AvailableFreeSpace -lt 3GB) { continue }
    if ($d.Name.Substring(0, 1) -eq $sysDrive.Substring(0, 1)) { continue }
    $otherSandbox = Join-Path $d.Name ('winnow-selftest-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    break
}
# Only on a CI runner does a move write the user's environment.
$userVariables = ($env:GITHUB_ACTIONS -eq 'true')

$savedEnv = @{ USERPROFILE = $env:USERPROFILE; LOCALAPPDATA = $env:LOCALAPPDATA; APPDATA = $env:APPDATA; TEMP = $env:TEMP }
$savedUserEnv = @{}
foreach ($t in $toolHomes.Values) {
    $savedEnv[$t.Var] = [Environment]::GetEnvironmentVariable($t.Var, 'Process')
    $savedUserEnv[$t.Var] = [Environment]::GetEnvironmentVariable($t.Var, 'User')
}
try {
    $env:USERPROFILE = $fakeHome; $env:LOCALAPPDATA = $fakeLocal; $env:APPDATA = $fakeRoaming
    $env:TEMP = Join-Path $fakeLocal 'Temp'
    foreach ($t in $toolHomes.Values) { [Environment]::SetEnvironmentVariable($t.Var, $t.Path, 'Process') }
    & $M {
        param($extra, $userVariables)
        Reset-WinnowGuardPolicy
        $all = @(Import-WinnowRule -RulePath $extra) + @(Import-WinnowRule -Refresh)
        foreach ($r in $all) { $r.MinBytes = 0; if ($r.Move) { $r.Move.MinBytes = 0 } }
        $script:WinnowRules = $all
        if (-not $userVariables) { $script:WinnowVariableTarget = 'Process' }
    } $testRules $userVariables
    $fakeScan = & $M { param($root) Invoke-WinnowScan -Root $root -NoProgress } $fake

    Test-ScanInvariant -Scan $fakeScan -Label 'fake drive'

    Test-Case 'fake drive: each planted item is found with its verdict' {
        $found = @{}
        foreach ($f in $fakeScan.Findings) { $found[$f.Path.Substring($fake.Length + 1)] = $f }
        $want = [ordered]@{
            'Users\me\AppData\Local\Maker\App\Cache'                  = 'appcache.conventional:Clean'
            'Users\me\AppData\Local\Keyed\App\Cache'                  = 'appcache.conventional:Clean'
            'Users\me\AppData\Local\uv\cache'                         = 'cache.uv:Clean'
            'Users\me\AppData\Local\Temp\old-download'                = 'temp.user:Clean'
            'Users\me\AppData\Local\Chat\app-1.0.0'                   = 'stale.squirrel:YourCall'
            'Users\me\.vscode\extensions\pub.tool-1.0.0'              = 'stale.extension:YourCall'
            'Users\me\AppData\Local\Docker\wsl\disk\docker_data.vhdx' = 'vdisk.docker:Move'
            'Users\me\AppData\Local\npm-cache\_cacache'               = 'cache.npm:Clean'
            'Users\me\AppData\Local\pip\cache'                        = 'cache.pip:Clean'
            'Users\me\AppData\Local\nuget\packages'                   = 'cache.nuget:Clean'
            'Users\me\AppData\Local\go\mod'                           = 'cache.go.mod:Clean'
            'Users\me\AppData\Local\ToolX\cache'                      = 'test.toolx:Clean'
            'Users\me\AppData\Local\ToolY\cache'                      = 'test.tooly:Clean'
        }
        foreach ($k in $want.Keys) {
            Assert-True $found.ContainsKey($k) "not found: $k (found: $(($found.Keys | Sort-Object) -join ', '))"
            Assert-Equal $want[$k] ("{0}:{1}" -f $found[$k].RuleId, $found[$k].Verdict) "wrong rule or verdict for $k"
        }
        Assert-Equal $want.Count $found.Count "unexpected findings: $(($found.Keys | Where-Object { -not $want.Contains($_) }) -join ', ')"
        Assert-Equal 'docker' $found['Users\me\AppData\Local\Docker\wsl\disk\docker_data.vhdx'].Id
    }

    Test-Case 'fake drive: the cache holding a key is held back for good' {
        $f = @($fakeScan.Findings | Where-Object { $_.Path -like '*\Keyed\App\Cache' })[0]
        Assert-True ($f.Suppressed -and $f.SuppressReason -match 'never removed') "not held back for good: $($f.SuppressReason)"
    }

    Test-Case 'fake drive: the map shows your files and app data' {
        $names = @($fakeScan.Map.Areas | ForEach-Object { $_.Name })
        foreach ($n in 'Your files', 'App data') { Assert-True ($names -contains $n) "no '$n' area: $($names -join ', ')" }
    }

    Test-Case 'fake drive: a second scan gives the same ids' {
        $rules = 'appcache.conventional', 'stale.squirrel'
        $again = & $M { param($root, $r) Invoke-WinnowScan -Root $root -NoProgress -RuleId $r } $fake $rules
        $first = @($fakeScan.Findings | Where-Object { $rules -contains $_.RuleId })
        Assert-True ($first.Count -ge 2) 'the first scan found nothing to compare'
        foreach ($f in $first) {
            $same = @($again.Findings | Where-Object { $_.RuleId -eq $f.RuleId -and $_.Path -eq $f.Path })
            Assert-Equal 1 $same.Count "$($f.Path) was not found again"
            Assert-Equal $f.Id $same[0].Id "the id of $($f.Title) changed between scans"
        }
    }

    Test-Case 'fake drive: Invoke-WinnowClean -WhatIf changes nothing' {
        Invoke-WinnowClean -Report $fakeScan -WhatIf -Quiet | Out-Null
        foreach ($f in $fakeScan.Findings) { Assert-True (Test-Path -LiteralPath $f.Path) "$($f.Path) is gone after -WhatIf" }
    }

    Test-Case 'fake drive: what can move is listed with the folder the tool uses' {
        $byId = @{}
        foreach ($m in $fakeScan.Movable) { $byId[$m.Id] = $m }
        foreach ($id in @($toolHomes.Keys) + 'docker') {
            Assert-True $byId.ContainsKey($id) "'$id' cannot move (movable: $(($byId.Keys | Sort-Object) -join ', '))"
        }
        foreach ($id in $toolHomes.Keys) { Assert-Equal $toolHomes[$id].Path $byId[$id].Path "$id would move the wrong folder" }
        Assert-Equal 'Guided' $byId['docker'].Kind 'Docker is moved by Winnow'
    }

    Test-Case 'fake drive: winnow move docker gives the steps and changes nothing' {
        $out = Invoke-WinnowMove docker -Report $fakeScan -Confirm:$false 6>&1 | Out-String
        Assert-True ($out -match 'Disk image location') "no steps shown: $out"
        Assert-True (Test-Path -LiteralPath $disk) 'the Docker disk is gone'
    }

    if (-not $otherSandbox) {
        Write-Host '  (moves skipped: no second fixed drive with 3 GB free)' -ForegroundColor DarkGray
    } else {
        Test-Case 'fake drive: winnow move asks once; Enter alone changes nothing' {
            $dest = Join-Path $otherSandbox 'prompt'
            & $M {
                param($report, $to)
                $script:TestAnswer = ''
                function script:Read-Host { $script:TestAnswer }
                try {
                    $script:WinnowLastReport = $report
                    Invoke-Winnow move toolx -To $to 6>&1 | Out-Null
                } finally {
                    Remove-Item -Path Function:\Read-Host
                    $script:WinnowLastReport = $null
                }
            } $fakeScan $dest
            Assert-True (Test-Path -LiteralPath $toolHomes['toolx'].Path) 'Enter alone moved the folder'
            Assert-False (Test-Path -LiteralPath $dest) 'Enter alone created the destination'
            Assert-Equal $toolHomes['toolx'].Path $env:WINNOW_TEST_TOOLX 'Enter alone changed the variable'
        }

        Test-Case 'fake drive: a move the tool does not confirm is put back' {
            $t = $toolHomes['tooly']
            [void](New-Item -ItemType Directory -Path $otherSandbox -Force)
            $dest = Join-Path $otherSandbox 'new-parent\tooly'
            $files = @(Get-ChildItem -LiteralPath $t.Path -Recurse -File).Count
            $rec = Invoke-WinnowMove tooly -Report $fakeScan -To $dest -Quiet -Confirm:$false
            Assert-Equal 'failed' $rec.State 'the move was reported done'
            Assert-True ($rec.Reason -match 'somewhere') "unexpected reason: $($rec.Reason)"
            Assert-Equal $files @(Get-ChildItem -LiteralPath $t.Path -Recurse -File).Count 'the original lost files'
            Assert-False (Test-Path -LiteralPath (Split-Path $dest -Parent)) 'the copy, or the folder made for it, was left behind'
            Assert-Equal $t.Path $env:WINNOW_TEST_TOOLY 'the variable was not put back'
            if ($userVariables) { Assert-Equal $null ([Environment]::GetEnvironmentVariable('WINNOW_TEST_TOOLY', 'User')) 'the user variable was not put back' }
        }

        foreach ($id in @($toolHomes.Keys | Where-Object { $_ -ne 'tooly' })) {
            $t = $toolHomes[$id]
            $body = {
                $dest = Join-Path $otherSandbox $id
                $files = @(Get-ChildItem -LiteralPath $t.Path -Recurse -File).Count
                $asked = [bool](Get-Command $t.Tool -CommandType Application -ErrorAction SilentlyContinue)

                $rec = Invoke-WinnowMove $id -Report $fakeScan -To $dest -Quiet -Confirm:$false
                Assert-Equal 'done' $rec.State "not moved: $($rec.Reason)"
                Assert-False (Test-Path -LiteralPath $t.Path) 'the old folder is still there'
                # npm writes a log into its cache each time it is asked.
                Assert-True (@(Get-ChildItem -LiteralPath $dest -Recurse -File).Count -ge $files) 'files went missing'
                Assert-Equal $dest ([Environment]::GetEnvironmentVariable($t.Var, 'Process')) "$($t.Var) does not name the new folder"
                if ($userVariables) { Assert-Equal $dest ([Environment]::GetEnvironmentVariable($t.Var, 'User')) 'the user variable was not set' }
                if ($asked) { Assert-True ($rec.Checked -match 'reports') "$($t.Tool) was not asked: $($rec.Checked)" }
                $acl = Get-Acl -LiteralPath $dest
                Assert-True $acl.AreAccessRulesProtected 'the new folder inherits permissions from its drive'
                $inner = Get-Acl -LiteralPath (Join-Path $dest $t.Blob)
                Assert-True (@($inner.Access | Where-Object { -not $_.IsInherited }).Count -eq 0) 'a copied file carries its own permissions'

                $undo = Undo-WinnowMove $id -Quiet -Confirm:$false
                Assert-Equal 'undone' $undo.State 'the move was not undone'
                Assert-True (@(Get-ChildItem -LiteralPath $t.Path -Recurse -File).Count -ge $files) 'not everything came back'
                Assert-False (Test-Path -LiteralPath $dest) 'the moved copy is still there'
                Assert-Equal $t.Path ([Environment]::GetEnvironmentVariable($t.Var, 'Process')) "$($t.Var) was not put back"
                if ($userVariables) { Assert-Equal $null ([Environment]::GetEnvironmentVariable($t.Var, 'User')) 'the user variable was not removed' }
                if ($asked) { Assert-True ($undo.Checked -match 'reports') "$($t.Tool) was not asked after the undo: $($undo.Checked)" }
            }.GetNewClosure()
            Test-Case "fake drive: $id moves to another drive and back, and $($t.Tool) finds it each time" $body
        }

        Test-Case 'fake drive: a move''s folder is open only to the user, SYSTEM and Administrators' {
            $dest = & $M { param($d, $s) New-WinnowPrivateFolder -Path $d -Source $s } (Join-Path $otherSandbox 'acl') $toolHomes['toolx'].Path
            $want = @([System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value, 'S-1-5-18', 'S-1-5-32-544') | Sort-Object
            $acl = Get-Acl -LiteralPath $dest
            $got = @($acl.Access | ForEach-Object { $_.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value } | Sort-Object)
            Assert-Equal ($want -join ',') ($got -join ',') 'unexpected people can open the folder'
            foreach ($a in $acl.Access) {
                Assert-Equal 'FullControl' ([string]$a.FileSystemRights) "rights: $($a.FileSystemRights)"
                Assert-Equal 'ContainerInherit, ObjectInherit' ([string]$a.InheritanceFlags) 'the folder''s contents would not inherit'
            }
        }

        Test-Case 'a move refuses a folder that is not empty, the same drive, a drive root and Windows' {
            $full = Join-Path $otherSandbox 'not-empty'
            New-Fixture (Join-Path $full 'x.txt')
            $src = $toolHomes['toolx'].Path
            foreach ($bad in @($full, (Join-Path $sandbox 'same-drive'), ($otherSandbox.Substring(0, 3)), (Join-Path $win 'x'), '\\server\share\x', 'relative\x')) {
                $v = & $M { param($p, $s) Test-WinnowMoveDestination -Path $p -Source $s } $bad $src
                Assert-False $v.Allowed "a move to '$bad' was allowed"
            }
        }
    }
} finally {
    # NullString: PowerShell would pass $null as '', which PowerShell 7 stores instead of deleting.
    $restore = { param($n, $v, $scope)
        if ($v) { [Environment]::SetEnvironmentVariable($n, $v, $scope) }
        else { [Environment]::SetEnvironmentVariable($n, [System.Management.Automation.Language.NullString]::Value, $scope) }
    }
    foreach ($k in $savedEnv.Keys) { & $restore $k $savedEnv[$k] 'Process' }
    if ($userVariables) {
        foreach ($k in $savedUserEnv.Keys) { & $restore $k $savedUserEnv[$k] 'User' }
    }
    & $M { Reset-WinnowGuardPolicy; Import-WinnowRule -Refresh | Out-Null; $script:WinnowLastReport = $null; $script:WinnowVariableTarget = 'User' }
}

# ==========================================================================
Write-Host ''
Write-Host 'SCAN - this drive' -ForegroundColor White
# ==========================================================================

if ($env:CI -and -not $env:WINNOW_FULL_SCAN) {
    Write-Host '  (skipped on CI; run the workflow by hand with full scan on)' -ForegroundColor DarkGray
} else {
    $scan = Get-WinnowReport
    Write-Host ('  (walked {0:N0} files in {1} s; scan {2} s; {3:0}% of {4:0} GB used explained)' -f `
        $scan.Walk.Files, $scan.Walk.Seconds, $scan.DurationSec, (100 * $scan.Map.ExplainedBytes / $scan.Map.UsedBytes), ($scan.Map.UsedBytes / 1GB)) -ForegroundColor DarkGray

    Test-ScanInvariant -Scan $scan -Label 'this drive'

    Test-Case 'this drive: Invoke-WinnowClean -WhatIf changes nothing' {
        $before = (Get-PSDrive -Name ($env:SystemDrive.Substring(0, 1))).Free
        Invoke-WinnowClean -Report $scan -WhatIf -Quiet | Out-Null
        $after = (Get-PSDrive -Name ($env:SystemDrive.Substring(0, 1))).Free
        # Allows for background churn.
        Assert-True ([math]::Abs($after - $before) -lt 200MB) 'free space moved during a WhatIf run'
    }
}

# Teardown
if (Test-Path $sandbox) {
    Get-ChildItem -LiteralPath $sandbox -Recurse -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Attributes -band [System.IO.FileAttributes]::ReparsePoint } |
        ForEach-Object { [void](Start-Process cmd.exe -ArgumentList @('/d', '/c', 'rmdir', "`"$($_.FullName)`"") -NoNewWindow -Wait) }
    [System.IO.Directory]::Delete($sandbox, $true)
}
if ($otherSandbox -and (Test-Path -LiteralPath $otherSandbox)) {
    [System.IO.Directory]::Delete($otherSandbox, $true)
}

# ==========================================================================
Write-Host ''
Write-Host ('-' * 60)
if ($script:Fail -eq 0) {
    Write-Host ("PASS   $($script:Pass) test(s)") -ForegroundColor Green
} else {
    Write-Host ("FAIL   $($script:Fail) of $($script:Pass + $script:Fail) test(s)") -ForegroundColor Red
    foreach ($f in $script:Failures) { Write-Host "  $f" -ForegroundColor DarkGray }
}
Write-Host ''
exit $script:Fail
