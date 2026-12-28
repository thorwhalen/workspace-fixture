<#
.SYNOPSIS
Checks a workspace: file names Windows accepts, PowerShell scripts that parse, required tools, and the steps of manifest.json.

.DESCRIPTION
Steps marked "changes": true run only with -AllowChanges. Exit code: 1 if any check failed.

.EXAMPLE
pwsh -File .claude/windows-check/Test-Workspace.ps1

.NOTES
SPDX-License-Identifier: MIT
#>
[CmdletBinding()]
param(
    [string]$Root,
    [string]$Manifest,
    [switch]$AllowChanges,
    [string]$Summary
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

$KitVersion = '2'
$Defaults = @{
    maxPathLength      = 180
    stepTimeoutSeconds = 300
}
$ScriptExtensions = @('.ps1', '.psm1', '.psd1')
$FragmentName = 'windows-check.json'
$VersionTimeoutSeconds = 30
$Schema = @{
    root     = @{ allowed = @('settings', 'requires', 'steps'); required = @() }
    fragment = @{ allowed = @('requires', 'steps'); required = @() }
    settings = @{ allowed = @($Defaults.Keys); required = @() }
    requires = @{ allowed = @('name', 'command', 'versionArg', 'required', 'install', 'why', 'os'); required = @('command') }
    steps    = @{ allowed = @('name', 'run', 'expectExit', 'expectOutput', 'creates', 'changes', 'os', 'timeoutSeconds'); required = @('name', 'run') }
}
$OsNames = @('windows', 'macos', 'linux')
$ReservedName = '^(CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(\..*)?$'
$ForbiddenChar = '[<>:"|?*\\\x00-\x1F]'
$Engine = "PowerShell $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))"

$Results = New-Object System.Collections.Generic.List[object]
function Add-Result([string]$Status, [string]$Check, [string]$Detail) {
    $Results.Add([pscustomobject]@{ Status = $Status; Check = $Check; Detail = $Detail })
    Write-Output ("[{0}] {1}: {2}" -f $Status, $Check, $Detail)
}

function Get-Keys([object]$Obj) { return @($Obj.PSObject.Properties | ForEach-Object { $_.Name }) }

function Get-Setting([object]$Config, [string]$Name) {
    if ($Config -and $Config.settings -and ((Get-Keys $Config.settings) -contains $Name)) { return $Config.settings.$Name }
    return $Defaults[$Name]
}

function Get-OsName {
    if ($env:OS -eq 'Windows_NT') { return 'windows' }
    if ($IsMacOS) { return 'macos' }
    return 'linux'
}

function Test-ForThisOs([object]$Entry) { return (-not $Entry.os) -or (@($Entry.os) -contains (Get-OsName)) }

function Resolve-Root([string]$Given) {
    if ($Given) { return (Resolve-Path -LiteralPath $Given -ErrorAction Stop).Path }
    $ErrorActionPreference = 'Continue'
    $top = $null
    if (Get-Command git -ErrorAction SilentlyContinue) { $top = & git -C $PSScriptRoot rev-parse --show-toplevel 2>$null }
    if ($top) { return (Resolve-Path -LiteralPath $top).Path }
    return (Get-Location).Path
}

function Test-Manifest([object]$Config, [string]$Source = '', [string]$Kind = 'root') {
    $problems = 0
    $prefix = if ($Source) { "${Source}: " } else { '' }
    $objects = @(@{ Kind = $Kind; Label = "${prefix}manifest"; Obj = $Config })
    if ($Config.settings -and $Kind -eq 'root') { $objects += @{ Kind = 'settings'; Label = "${prefix}settings"; Obj = $Config.settings } }
    $i = 0; foreach ($r in @($Config.requires | Where-Object { $null -ne $_ })) { $objects += @{ Kind = 'requires'; Label = "${prefix}requires[$i]"; Obj = $r }; $i++ }
    $i = 0; foreach ($s in @($Config.steps | Where-Object { $null -ne $_ })) { $objects += @{ Kind = 'steps'; Label = "${prefix}steps[$i]"; Obj = $s }; $i++ }
    foreach ($o in $objects) {
        $keys = Get-Keys $o.Obj
        foreach ($k in $keys) { if ($Schema[$o.Kind].allowed -notcontains $k) { Add-Result FAIL 'manifest' "$($o.Label): unknown key '$k' (allowed: $($Schema[$o.Kind].allowed -join ', '))"; $problems++ } }
        foreach ($k in $Schema[$o.Kind].required) { if ($keys -notcontains $k -or -not $o.Obj.$k) { Add-Result FAIL 'manifest' "$($o.Label): missing '$k'"; $problems++ } }
        if ($o.Obj.os -and ($o.Kind -eq 'steps' -or $o.Kind -eq 'requires')) {
            foreach ($n in @($o.Obj.os)) { if ($OsNames -notcontains $n) { Add-Result FAIL 'manifest' "$($o.Label): unknown os '$n' (allowed: $($OsNames -join ', '))"; $problems++ } }
        }
    }
    if ($problems -eq 0) { Add-Result PASS 'manifest' ("{0}{1} requirement(s), {2} step(s)" -f $prefix, @($Config.requires | Where-Object { $null -ne $_ }).Count, @($Config.steps | Where-Object { $null -ne $_ }).Count) }
}

function Get-WorkspaceFiles([string]$Dir) {
    $ErrorActionPreference = 'Continue'
    if (Get-Command git -ErrorAction SilentlyContinue) {
        $staged = (& git -C $Dir ls-files -s -z 2>$null) -join "`n"
        if ($LASTEXITCODE -eq 0) {
            $untracked = (& git -C $Dir ls-files -z --others --exclude-standard 2>$null) -join "`n"
            $tracked = @($staged -split "`0" | Where-Object { $_ } | ForEach-Object {
                $meta, $path = $_ -split "`t", 2
                [pscustomobject]@{ Path = $path; IsLink = ($meta -like '120000 *'); Tracked = $true }
            })
            $others = @($untracked -split "`0" | Where-Object { $_ } | ForEach-Object { [pscustomobject]@{ Path = $_; IsLink = $false; Tracked = $false } })
            return @($tracked + $others)
        }
    }
    $base = $Dir.TrimEnd('\', '/').Length + 1
    return @(Get-ChildItem -LiteralPath $Dir -Recurse -Force -File -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -notmatch '[\\/]\.git[\\/]' } |
        ForEach-Object {
            [pscustomobject]@{
                Path   = $_.FullName.Substring($base) -replace '\\', '/'
                IsLink = [bool]($_.Attributes -band [System.IO.FileAttributes]::ReparsePoint)
                Tracked = $true
            }
        })
}

function Test-Hygiene([object[]]$Files, [int]$MaxPathLength) {
    $problems = 0
    foreach ($f in $Files) {
        if ($f.IsLink) { Add-Result FAIL 'hygiene' "symlink (a plain text file on a Windows checkout): $($f.Path)"; $problems++ }
        foreach ($segment in ($f.Path -split '/')) {
            if ($segment -match $ReservedName) { Add-Result FAIL 'hygiene' "reserved Windows name '$segment': $($f.Path)"; $problems++ }
            if ($segment -match $ForbiddenChar) { Add-Result FAIL 'hygiene' "character Windows forbids in '$segment': $($f.Path)"; $problems++ }
            if ($segment -match '[. ]$') { Add-Result FAIL 'hygiene' "name ends in a dot or space '$segment': $($f.Path)"; $problems++ }
        }
        if ($f.Path.Length -gt $MaxPathLength) {
            Add-Result FAIL 'hygiene' "path longer than $MaxPathLength characters ($($f.Path.Length)): $($f.Path)"; $problems++
        }
    }
    $Files | Group-Object { $_.Path.ToLowerInvariant() } | Where-Object { $_.Count -gt 1 } | ForEach-Object {
        Add-Result FAIL 'hygiene' ("paths differing only by case: " + (($_.Group | ForEach-Object { $_.Path }) -join ', '))
        $problems++
    }
    if ($problems -eq 0) { Add-Result PASS 'hygiene' "$($Files.Count) paths checked" }
}

function Test-ScriptEncoding([byte[]]$Bytes) {
    if ($Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF) { return $true }
    if ($Bytes.Length -ge 2 -and (($Bytes[0] -eq 0xFF -and $Bytes[1] -eq 0xFE) -or ($Bytes[0] -eq 0xFE -and $Bytes[1] -eq 0xFF))) { return $true }
    return -not ([System.Text.Encoding]::GetEncoding(28591).GetString($Bytes) -match '[\x80-\xFF]')
}

function Test-Scripts([string]$Dir, [object[]]$Scripts) {
    if ($Scripts.Count -eq 0) { Add-Result SKIP 'scripts' 'no PowerShell scripts'; return }
    foreach ($s in $Scripts) {
        $full = Join-Path $Dir $s.Path
        if (-not (Test-Path -LiteralPath $full)) { Add-Result WARN 'scripts' "tracked but absent from the working tree: $($s.Path)"; continue }
        $encodingOk = Test-ScriptEncoding ([System.IO.File]::ReadAllBytes($full))
        if (-not $encodingOk) { Add-Result FAIL 'scripts' "non-ASCII without a UTF-8 BOM (Windows PowerShell 5.1 reads it as ANSI): $($s.Path)" }
        $tokens = $null; $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($full, [ref]$tokens, [ref]$errors)
        if ($errors.Count -gt 0) {
            Add-Result FAIL 'scripts' ("does not parse under {0}: {1} (line {2}: {3})" -f $Engine, $s.Path, $errors[0].Extent.StartLineNumber, $errors[0].Message)
        }
        elseif ($encodingOk) { Add-Result PASS 'scripts' "parses under ${Engine}: $($s.Path)" }
    }
}

function Test-StepCoverage([object[]]$Scripts, [object[]]$Steps) {
    $runText = (@($Steps | ForEach-Object { $_.run }) -join "`n") -replace '\\', '/'
    foreach ($s in @($Scripts | Where-Object { $_.Path -like '*.ps1' })) {
        if ($runText.IndexOf($s.Path, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) { Add-Result WARN 'coverage' "no step runs $($s.Path)" }
    }
}

function Merge-Requirements([object[]]$Requirements) {
    $here = @($Requirements | Where-Object { $_.command -and (Test-ForThisOs $_) })
    $merged = @()
    foreach ($group in ($here | Group-Object { $_.command })) {
        $first = $group.Group[0]
        $whys = @($group.Group | ForEach-Object { $_.why } | Where-Object { $_ } | Select-Object -Unique)
        $entry = [pscustomobject]@{
            name = $first.name; command = $first.command; versionArg = $first.versionArg; install = $first.install; os = $first.os
            required = (@($group.Group | Where-Object { $_.required -ne $false }).Count -gt 0)
            why = ($whys -join '; ')
        }
        $merged += $entry
    }
    $elsewhere = @($Requirements | Where-Object { $_.command -and -not (Test-ForThisOs $_) -and (@($merged | ForEach-Object { $_.command }) -notcontains $_.command) })
    return @($merged + $elsewhere)
}

function Test-Requirements([string]$Dir, [object[]]$Requirements) {
    foreach ($r in $Requirements) {
        if (-not $r.command) { continue }
        $name = if ($r.name) { $r.name } else { $r.command }
        if (-not (Test-ForThisOs $r)) { Add-Result SKIP 'requires' "$name (not for this OS)"; continue }
        $status = if ($r.required -eq $false) { 'WARN' } else { 'FAIL' }
        $hint = ''
        if ($r.why) { $hint += " (needed for: $($r.why))" }
        if ($r.install) { $hint += " - install: $($r.install)" }
        $cmd = Get-Command $r.command -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $cmd) { Add-Result $status 'requires' "$name not found$hint"; continue }
        if (-not $r.versionArg) { Add-Result PASS 'requires' "${name}: present"; continue }
        $run = Invoke-Child $Dir ("& '{0}' {1}" -f ($cmd.Source -replace "'", "''"), $r.versionArg) $VersionTimeoutSeconds
        $first = @($run.Output -split "`r?`n" | Where-Object { $_.Trim() })[0]
        if ($run.TimedOut -or $run.ExitCode -ne 0 -or -not $first) {
            $how = if ($run.TimedOut) { "did not answer within $VersionTimeoutSeconds s" } else { "failed (exit $($run.ExitCode))" }
            Add-Result $status 'requires' "$name is on PATH but '$($r.command) $($r.versionArg)' $how$hint"
        }
        else { Add-Result PASS 'requires' "${name}: $($first.Trim())" }
    }
}

function Get-EnginePath {
    $exe = if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh' } else { 'powershell' }
    if ($env:OS -eq 'Windows_NT') { $exe += '.exe' }
    return (Join-Path $PSHOME $exe)
}

function Stop-ProcessTree([System.Diagnostics.Process]$Process) {
    try { $Process.Kill($true); return } catch { }
    if ($env:OS -eq 'Windows_NT') { $ErrorActionPreference = 'Continue'; & taskkill /T /F /PID $Process.Id 2>&1 | Out-Null }
    try { $Process.Kill() } catch { }
}

function Invoke-Child([string]$Dir, [string]$Command, [int]$TimeoutSeconds) {
    $script = '[Console]::OutputEncoding = [System.Text.Encoding]::UTF8; $ProgressPreference = ''SilentlyContinue''; $global:LASTEXITCODE = 0' +
        "`ntry {`n$Command`n} catch { [Console]::Error.WriteLine(`$_.ToString()); exit 1 }`nexit `$LASTEXITCODE"
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = Get-EnginePath
    $psi.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -OutputFormat Text -EncodedCommand ' +
        [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($script))
    $psi.WorkingDirectory = $Dir
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $p = [System.Diagnostics.Process]::Start($psi)
    $out = $p.StandardOutput.ReadToEndAsync()
    $err = $p.StandardError.ReadToEndAsync()
    $reason = $null
    if (-not $p.WaitForExit($TimeoutSeconds * 1000)) { $reason = "timed out after $TimeoutSeconds s" }
    else {
        $left = [int][Math]::Max(1000, ($deadline - (Get-Date)).TotalMilliseconds)
        if (-not ($out.Wait($left) -and $err.Wait($left))) {
            $reason = 'exited, but a process it started kept its output open (still running: this check does not stop it)'
        }
    }
    if ($reason) {
        Stop-ProcessTree $p
        return [pscustomobject]@{ TimedOut = $true; Reason = $reason; ExitCode = $null; Output = '' }
    }
    $p.WaitForExit()
    return [pscustomobject]@{ TimedOut = $false; ExitCode = $p.ExitCode; Output = $out.Result + $err.Result }
}

function Test-Steps([string]$Dir, [object[]]$Steps, [int]$DefaultTimeout, [bool]$RunChanges) {
    foreach ($s in $Steps) {
        if (-not $s.run -or -not $s.name) { continue }
        $label = "step '$($s.name)'" + $(if ($s._from) { " ($($s._from))" } else { '' })
        if (-not (Test-ForThisOs $s)) { Add-Result SKIP 'steps' "$label (not for this OS)"; continue }
        if ($s.changes -eq $true -and -not $RunChanges) { Add-Result SKIP 'steps' "$label changes the machine; run with -AllowChanges"; continue }
        $timeout = if ($s.timeoutSeconds) { [int]$s.timeoutSeconds } else { $DefaultTimeout }
        $expectExit = if ($null -ne $s.expectExit) { [int]$s.expectExit } else { 0 }
        $started = Get-Date
        $r = Invoke-Child $Dir $s.run $timeout
        $tail = (($r.Output -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -Last 3) -join ' | ')
        if ($r.TimedOut) { Add-Result FAIL 'steps' "$label $($r.Reason)"; continue }
        $why = @()
        if ($r.ExitCode -ne $expectExit) { $why += "exit $($r.ExitCode), expected $expectExit" }
        if ($s.expectOutput -and $r.Output -notmatch $s.expectOutput) { $why += "output does not match /$($s.expectOutput)/" }
        foreach ($c in @($s.creates | Where-Object { $_ })) {
            $target = Join-Path $Dir $c
            if (-not (Test-Path -LiteralPath $target)) { $why += "did not create $c" }
            elseif ((Get-Item -LiteralPath $target).LastWriteTime -lt $started.AddSeconds(-2)) { $why += "did not rewrite $c (older than the run)" }
        }
        if ($why.Count -gt 0) { Add-Result FAIL 'steps' ("$label - " + ($why -join '; ') + " - output: $tail") }
        else { Add-Result PASS 'steps' $label }
    }
}

function Write-Summary([string]$Path, [string]$Context) {
    $lines = @('### Workspace check', '', $Context, '', '| Status | Check | Detail |', '|---|---|---|')
    $lines += $Results | ForEach-Object { "| $($_.Status) | $($_.Check) | $($_.Detail -replace '\|', '\|') |" }
    [System.IO.File]::AppendAllText($Path, (($lines + '') -join "`n") + "`n", (New-Object System.Text.UTF8Encoding($false)))
}

$workspace = Resolve-Root $Root
if (-not $Manifest) {
    $candidate = Join-Path $PSScriptRoot 'manifest.json'
    if (Test-Path -LiteralPath $candidate) { $Manifest = $candidate }
}
$context = "windows-check $KitVersion, $Engine on $([System.Environment]::OSVersion.VersionString)"
Write-Output "Workspace: $workspace"
Write-Output "Engine: $context"
Write-Output "Manifest: $(if ($Manifest) { $Manifest } else { 'none (skill fragments, hygiene and scripts only)' })"

$files = Get-WorkspaceFiles $workspace
$config = $null
$requires = @()
$steps = @()
$sources = @()
if ($Manifest -and (Split-Path -Leaf $Manifest) -eq $FragmentName) {
    Add-Result FAIL 'manifest' "the main manifest must not be named $FragmentName (that name marks a skill's fragment): rename it manifest.json"
}
elseif ($Manifest) { $sources += , @($Manifest, '', 'root') }
foreach ($f in @($files | Where-Object { $_.Tracked -and -not $_.IsLink -and ($_.Path -split '/')[-1] -eq $FragmentName })) {
    $sources += , @((Join-Path $workspace $f.Path), $f.Path, 'fragment')
}
foreach ($src in $sources) {
    $parsed = $null
    $raw = ''
    try { $raw = Get-Content -Raw -Encoding UTF8 -LiteralPath $src[0]; $parsed = $raw | ConvertFrom-Json }
    catch { Add-Result FAIL 'manifest' "does not parse as JSON (no comments or trailing commas): $($src[0]) - $($_.Exception.Message)"; continue }
    if (-not "$raw".TrimStart().StartsWith('{') -or -not ($parsed -is [System.Management.Automation.PSCustomObject])) {
        Add-Result FAIL 'manifest' "not a JSON object: $($src[0])"; continue
    }
    Test-Manifest $parsed $src[1] $src[2]
    if ($src[2] -eq 'root') { $config = $parsed }
    $requires += @($parsed.requires | Where-Object { $null -ne $_ })
    foreach ($st in @($parsed.steps | Where-Object { $null -ne $_ })) {
        if ($src[1]) { $st | Add-Member -NotePropertyName '_from' -NotePropertyValue $src[1] -Force }
        $steps += $st
    }
}
$self = $PSCommandPath -replace '\\', '/'
$scripts = @($files | Where-Object {
    -not $_.IsLink -and ($ScriptExtensions -contains [System.IO.Path]::GetExtension($_.Path).ToLowerInvariant()) -and
    -not $self.EndsWith('/' + $_.Path, [System.StringComparison]::OrdinalIgnoreCase)
})
Test-Hygiene $files ([int](Get-Setting $config 'maxPathLength'))
Test-Scripts $workspace $scripts
if ($sources.Count -gt 0) {
    Test-StepCoverage $scripts $steps
    Test-Requirements $workspace (Merge-Requirements $requires)
    Test-Steps $workspace $steps ([int](Get-Setting $config 'stepTimeoutSeconds')) $AllowChanges.IsPresent
}

if ($Summary) { Write-Summary $Summary $context }
$count = @{ FAIL = 0; WARN = 0; PASS = 0; SKIP = 0 }
$Results | Group-Object Status | ForEach-Object { $count[$_.Name] = $_.Count }
Write-Output ''
Write-Output ("{0} failed, {1} warnings, {2} passed, {3} skipped" -f $count.FAIL, $count.WARN, $count.PASS, $count.SKIP)
if ($count.FAIL -gt 0) { exit 1 }
exit 0
