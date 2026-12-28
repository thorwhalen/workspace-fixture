<#
.SYNOPSIS
One step of the path a person follows to set up a workspace: clone it, install Claude Code, install its plugin, sign in to GitHub.

.DESCRIPTION
The manifest next to this script runs each -Step in this order, each in a fresh process:
  clone             a fresh HTTPS clone, at the commit under test in CI, that git sees as unmodified
  before            the requirements check says Claude Code is missing, and nothing else is wrong
  install           Claude Code's documented one-line installer
  after             the same requirements check passes
  validate          claude plugin validate, on the marketplace and on each plugin it lists
  marketplace       claude plugin marketplace add ./ and plugin install, with an empty Claude Code configuration
  project-settings  with another empty configuration: .claude/settings.json registers the marketplace by itself, only
                    once the folder is trusted, and the plugin then installs
  sign-in           gh auth login --web, with no keyboard, shows a code and the address to type it at; nobody signs in

The steps share one folder in the temporary folder; clone empties it. No step needs an account: a Claude Code session
that is not signed in still registers the project's marketplaces before it says so.
Made for throwaway CI machines: install puts Claude Code on this computer.

This file is ASCII-only on purpose: it must run under Windows PowerShell 5.1 without a BOM.

.PARAMETER Source
What clone clones. Default: where this copy came from (its git remote 'origin').

.NOTES
SPDX-License-Identifier: MIT
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('clone', 'before', 'install', 'after', 'validate', 'marketplace', 'project-settings', 'sign-in')]
    [string]$Step,
    [string]$Source
)

$SignInSeconds = 60   # how long gh may take to get a code from GitHub

$work = Join-Path ([System.IO.Path]::GetTempPath()) 'claude-install-path'
$clone = Join-Path $work 'clone'
$onWindows = $env:OS -eq 'Windows_NT'
# Where the installer puts claude. A terminal opened after the install finds it by itself; these processes are older.
$env:PATH = (Join-Path (Join-Path $HOME '.local') 'bin') + [System.IO.Path]::PathSeparator + $env:PATH
# git must never stop on a question.
$env:GIT_TERMINAL_PROMPT = '0'
$env:GCM_INTERACTIVE = 'never'
$env:DISABLE_AUTOUPDATER = '1'

function Invoke-Tool([string]$What, [scriptblock]$Command, [int]$Expect = 0) {
    # The command's output as one text; a throw (the step then fails, with that output) on another exit code.
    $global:LASTEXITCODE = -1   # stays so when the program is not there: PowerShell then only writes an error
    $out = (& $Command 2>&1 | ForEach-Object { "$_" }) -join "`n"
    if ($LASTEXITCODE -ne $Expect) { throw "$What exited $LASTEXITCODE, expected ${Expect}: $out" }
    return $out
}

function Read-Json([string]$Path) { return Get-Content -Raw -Encoding UTF8 -LiteralPath $Path | ConvertFrom-Json }

function Assert-Unmodified([string]$After) {
    $changes = Invoke-Tool 'git status' { git -C $clone status --porcelain --ignored }
    if ($changes) { throw "$After left changes in the clone: $changes" }
}

function Use-EmptyConfig([string]$Name) {
    $env:CLAUDE_CONFIG_DIR = Join-Path $work $Name
    if (Test-Path -LiteralPath $env:CLAUDE_CONFIG_DIR) { Remove-Item -Recurse -Force -LiteralPath $env:CLAUDE_CONFIG_DIR }
    New-Item -ItemType Directory -Path $env:CLAUDE_CONFIG_DIR | Out-Null
}

function Get-Marketplace {
    # The clone's marketplace: its name, its plugins with their folders, and the first one's id.
    $market = Read-Json (Join-Path $clone '.claude-plugin/marketplace.json')
    $plugins = @($market.plugins)
    return [pscustomobject]@{ Name = $market.name; Plugins = $plugins; Id = "$($plugins[0].name)@$($market.name)" }
}

function Test-Registered([string]$Marketplace) {
    $listed = Invoke-Tool 'claude plugin marketplace list' { claude plugin marketplace list --json }
    return $listed -match ('"name":\s*"' + [regex]::Escape($Marketplace) + '"')
}

function Assert-PluginInstalls([string]$Id) {
    [void](Invoke-Tool 'claude plugin install' { claude plugin install $Id --scope project })
    $listed = Invoke-Tool 'claude plugin list' { claude plugin list }
    # The plugin's own entry: its name, then its version, scope and status, up to the next plugin's name.
    if ($listed -notmatch ([regex]::Escape($Id) + '(?:(?!\S+@\S+)[\s\S])*?Status:\W*enabled')) { throw "$Id is not listed as enabled: $listed" }
    # Claude Code loads the skills from its own copy of the plugin.
    $skills = { param($Folder) @(Get-ChildItem -LiteralPath $Folder -Recurse -Filter 'SKILL.md' | ForEach-Object { $_.Directory.Name } | Sort-Object) -join ' ' }
    $expected = & $skills (Join-Path $clone 'plugins')
    $copied = & $skills (Join-Path $env:CLAUDE_CONFIG_DIR 'plugins/cache')
    if (-not $expected -or $copied -ne $expected) { throw "the installed copy of $Id has the skills '$copied', not '$expected'" }
}

function Test-Requirements([int]$Expect) {
    $folder = Join-Path $clone '.claude/windows-check'
    return Invoke-Tool 'the requirements check' {
        & (Join-Path $folder 'Test-Workspace.ps1') -Root $clone -Manifest (Join-Path $folder 'claude-code.json')
    } $Expect
}

switch ($Step) {
    'clone' {
        if (Test-Path -LiteralPath $work) { Remove-Item -Recurse -Force -LiteralPath $work }
        New-Item -ItemType Directory -Path $work | Out-Null
        if (-not $Source) { $Source = Invoke-Tool 'git remote' { git -C $PSScriptRoot remote get-url origin } }
        if ($env:GITHUB_ACTIONS -and $Source -notmatch '^https://') { throw "not an HTTPS address: $Source" }
        [void](Invoke-Tool 'git clone' { git clone --quiet $Source $clone })
        if ($env:GITHUB_SHA) {
            [void](Invoke-Tool 'git fetch' { git -C $clone fetch --quiet origin $env:GITHUB_SHA })
            [void](Invoke-Tool 'git checkout' { git -C $clone checkout --quiet --detach FETCH_HEAD })
        }
        Assert-Unmodified 'git clone'
        Write-Output "cloned $Source"
    }
    'before' {
        $out = Test-Requirements 1
        if ($out -notmatch '\[FAIL\] requires: Claude Code not found' -or $out -notmatch '(?m)^1 failed,') { throw "expected one failure, Claude Code missing: $out" }
        Write-Output 'Claude Code reported missing'
    }
    'install' {
        $global:LASTEXITCODE = 0
        if ($onWindows) { & { Invoke-RestMethod https://claude.ai/install.ps1 | Invoke-Expression } }   # in a block: it changes settings of its scope
        else { bash -c 'set -o pipefail; curl -fsSL https://claude.ai/install.sh | bash' }
        if ($LASTEXITCODE -ne 0) { throw "the installer exited $LASTEXITCODE" }
        Write-Output "installed: $(Invoke-Tool 'claude --version' { claude --version })"
    }
    'after' {
        $out = Test-Requirements 0
        if ($out -notmatch '\[PASS\] requires: Claude Code: \d') { throw "Claude Code's version is not in the report: $out" }
        Write-Output 'Claude Code reported present'
    }
    'validate' {
        Use-EmptyConfig 'config-validate'
        $plugins = (Get-Marketplace).Plugins
        foreach ($folder in @('.') + @($plugins | ForEach-Object { $_.source })) {
            [void](Invoke-Tool "claude plugin validate $folder" { claude plugin validate (Join-Path $clone $folder) })
        }
        Write-Output "valid: $($plugins.Count) plugin(s) and their marketplace"
    }
    'marketplace' {
        Use-EmptyConfig 'config-marketplace'
        $market = Get-Marketplace
        Set-Location -LiteralPath $clone
        [void](Invoke-Tool 'claude plugin marketplace add' { claude plugin marketplace add ./ })
        Assert-PluginInstalls $market.Id
        Assert-Unmodified 'the install'
        Write-Output "$($market.Id) installed and enabled"
    }
    'project-settings' {
        Use-EmptyConfig 'config-project'
        $market = Get-Marketplace
        Set-Location -LiteralPath $clone
        # A session with no account ends with exit 1, after it has read the project's settings.
        $session = { '' | claude -p 'hello' }
        $out = Invoke-Tool 'a session in the untrusted folder' $session 1
        if ($out -notmatch 'projects\["(?<folder>.+?)"\]\.hasTrustDialogAccepted') { throw "the session did not say the folder is untrusted: $out" }
        if (Test-Registered $market.Name) { throw "$($market.Name) is registered although the folder is not trusted" }
        $folder = ('{"path":"' + $Matches.folder + '"}' | ConvertFrom-Json).path   # the message writes it as JSON does
        # What the trust question writes when a person says yes.
        $trust = @{ projects = @{ $folder = @{ hasTrustDialogAccepted = $true } } } | ConvertTo-Json -Depth 5
        [System.IO.File]::WriteAllText((Join-Path $env:CLAUDE_CONFIG_DIR '.claude.json'), $trust)
        $out = Invoke-Tool 'a session in the trusted folder' $session 1
        if (-not (Test-Registered $market.Name)) { throw "$($market.Name) is not registered in a trusted folder: $out" }
        Assert-PluginInstalls $market.Id
        Assert-Unmodified 'the session and the install'
        Write-Output "$($market.Name) registered once trusted"
    }
    'sign-in' {
        # No account and no keyboard: gh must show its code and wait. The code is never printed here.
        $env:GH_CONFIG_DIR = Join-Path $work 'gh'
        foreach ($name in 'GH_TOKEN', 'GITHUB_TOKEN') { Remove-Item "Env:$name" -ErrorAction SilentlyContinue }
        $code = '[0-9A-Z]{4}-[0-9A-Z]{4}(?![\w-])'
        $files = @{}
        foreach ($name in 'in', 'out', 'err') { $files[$name] = Join-Path $work "gh-$name.txt"; [System.IO.File]::WriteAllText($files[$name], '') }
        $gh = Start-Process gh -ArgumentList 'auth login --hostname github.com --git-protocol https --web' -PassThru -NoNewWindow -ErrorAction Stop `
            -RedirectStandardInput $files['in'] -RedirectStandardOutput $files['out'] -RedirectStandardError $files['err']
        if (-not $gh) { throw 'gh did not start' }
        $deadline = (Get-Date).AddSeconds($SignInSeconds)
        do {
            Start-Sleep -Milliseconds 500
            $shown = (Get-Content -LiteralPath $files['out'], $files['err']) -join "`n"
            # The code as gh presents it, which differs once gh has copied it to a clipboard, while gh waits for it to be typed.
            $ok = $shown -cmatch "[Oo]ne-time code(:\s*| \()$code" -and $shown -match 'github\.com/login/device(?![/\w])' -and -not $gh.HasExited
        } until ($ok -or $gh.HasExited -or (Get-Date) -gt $deadline)
        if (-not $gh.HasExited) { Stop-Process -Id $gh.Id -Force }
        if (-not $ok) { throw "gh showed no code: $($shown -creplace '[0-9A-Z]{4}-[0-9A-Z]*', '(code)')" }
        Write-Output 'code shown, with the address to type it at'
    }
}
exit 0
