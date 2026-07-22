<#
.SYNOPSIS
    ITOps Offboarding Console — Microsoft 365 user offboarding tool for IT administrators.

.DESCRIPTION
    Single-file PowerShell 7 script presenting a TUI for offboarding Microsoft 365 users.
    Supports two flows:
      • Flow v1   — full offboarding (12 steps): disable, revoke, remove roles/MFA/groups,
                    hide from GAL, convert mailbox to shared, delegate, grant OneDrive, remove licenses
      • Flow Lite — lightweight offboarding (6 steps): disable, revoke, remove MFA, hide from GAL,
                    set retention

    Generates a local audit log (audit.json + console.log) and optional webhook POST per run.
    Dry-run mode prevents all write operations while exercising the full flow pipeline.

    Authentication: browser-based interactive login only. No device code. No hardcoded IDs.
    Requires Global Administrator in the target Microsoft 365 tenant.

.NOTES
    Version:  1.0.0
    Platform: macOS and Windows
    Runtime:  PowerShell 7.0+
#>

#Requires -Version 7.0

param(
    # Path to a CSV/text file of users to offboard sequentially (Flow v1).
    # When supplied, the tool skips the interactive menu and runs batch mode.
    # Accepts either a headered CSV with an Email/UserPrincipalName/UPN column,
    # or a plain one-email-per-line text file. Blank lines and #-comments ignored.
    [Parameter()] [string] $CsvPath,

    # Run the batch in dry-run mode (no changes). If omitted, batch mode prompts
    # once interactively. Ignored in interactive menu mode.
    [Parameter()] [switch] $DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ══════════════════════════════════════════════════════════════════════════════
# SECTION 1 — Constants
#
# Single place to update tool version and all module pins.
# ══════════════════════════════════════════════════════════════════════════════

$script:TOOL_NAME    = 'ITOps Offboarding Console'
$script:TOOL_VERSION = '1.0.0'

# Module requirements.
# Value = required version string (exact pin) or $null (any installed version is accepted).
# ExchangeOnlineManagement is pinned to 3.6.0:
#   3.7.x has a macOS browser-auth regression (PlatformNotSupportedException on macOS 26+).
#   Do not change this pin without explicit verification on macOS.
$script:MODULE_REQUIREMENTS = [ordered]@{
    'ExchangeOnlineManagement'                     = '3.6.0'
    'Microsoft.Graph.Authentication'               = $null
    'Microsoft.Graph.Users'                        = $null
    'Microsoft.Graph.Users.Actions'                = $null  # Set-MgUserLicense lives here
    'Microsoft.Graph.Groups'                       = $null
    'Microsoft.Graph.Identity.SignIns'             = $null
    'Microsoft.Graph.Identity.DirectoryManagement' = $null
    'Microsoft.Graph.Files'                        = $null
    'Microsoft.PowerShell.ConsoleGuiTools'         = $null
    'PwshSpectreConsole'                           = $null
}

# Fallback delegate for batch Flow v1 when a user has no manager in Graph.
# Their mailbox + OneDrive are reassigned here instead.
$script:BATCH_DELEGATE_FALLBACK = 'archives@bhiveworkspace.com'

$script:GRAPH_SCOPES = @(
    'User.ReadWrite.All'
    'Group.ReadWrite.All'
    'GroupMember.ReadWrite.All'
    'Directory.ReadWrite.All'
    'RoleManagement.ReadWrite.Directory'
    'UserAuthenticationMethod.ReadWrite.All'
    'Files.ReadWrite.All'
    'Sites.ReadWrite.All'
    'Organization.Read.All'
)

# ══════════════════════════════════════════════════════════════════════════════
# SECTION 2 — Prerequisite check & installer
# ══════════════════════════════════════════════════════════════════════════════

function Test-ModuleRequirement {
    <#
    .SYNOPSIS
        Returns $true if the named module is available at the required version (or any version
        when RequiredVersion is empty), $false otherwise.
    #>
    param(
        [Parameter(Mandatory)] [string] $Name,
        [Parameter()]          [string] $RequiredVersion = ''
    )

    $available = Get-Module -ListAvailable -Name $Name
    if (-not $available) { return $false }

    if ($RequiredVersion) {
        # Must find an entry whose Version exactly matches the pin.
        return [bool]($available | Where-Object { $_.Version -eq [version]$RequiredVersion })
    }

    return $true  # Any version satisfies an unpinned requirement.
}

function Install-Prerequisites {
    <#
    .SYNOPSIS
        Checks all required modules. If any are missing or at the wrong version:
          1. Shows a summary of what will be installed.
          2. Prompts for consent.
          3. Installs each module.
          4. Prints a restart notice and exits.
        If all modules are already present at correct versions, returns normally.

    .NOTES
        PowerShell cannot reliably swap loaded module versions in a running session,
        so we always exit after installing rather than attempting to proceed.
    #>

    # Belt-and-suspenders version check.
    # #Requires -Version 7.0 at the top of this file handles this before any code
    # executes, but this produces a human-readable message if the script is
    # invoked in an unusual way (dot-sourced, etc.).
    if ($PSVersionTable.PSVersion.Major -lt 7) {
        Write-Host ''
        Write-Host '  ERROR: This script requires PowerShell 7 or later.' -ForegroundColor Red
        Write-Host '         Download: https://aka.ms/powershell' -ForegroundColor Yellow
        Write-Host ''
        exit 1
    }

    # Build the list of modules that need action.
    $toInstall = [System.Collections.Generic.List[hashtable]]::new()

    foreach ($moduleName in $script:MODULE_REQUIREMENTS.Keys) {
        $pinned    = $script:MODULE_REQUIREMENTS[$moduleName]
        $pinnedStr = if ($null -ne $pinned) { $pinned } else { '' }

        if (-not (Test-ModuleRequirement -Name $moduleName -RequiredVersion $pinnedStr)) {
            $toInstall.Add(@{
                Name            = $moduleName
                RequiredVersion = $pinnedStr
            })
        }
    }

    if ($toInstall.Count -eq 0) {
        return  # All modules are present at correct versions — proceed normally.
    }

    # ── Display install summary ───────────────────────────────────────────────

    Write-Host ''
    Write-Host "  $($script:TOOL_NAME) v$($script:TOOL_VERSION) — Module Setup Required" -ForegroundColor Cyan
    Write-Host '  ──────────────────────────────────────────────────────────────────' -ForegroundColor DarkGray
    Write-Host ''
    Write-Host '  The following modules need to be installed or updated:' -ForegroundColor White
    Write-Host ''

    foreach ($mod in $toInstall) {
        $versionLabel = if ($mod.RequiredVersion) {
            "v$($mod.RequiredVersion)  [pinned]"
        } else {
            'latest'
        }
        Write-Host ("    • {0,-48} {1}" -f $mod.Name, $versionLabel) -ForegroundColor Yellow
    }

    Write-Host ''

    # ── Consent prompt ────────────────────────────────────────────────────────

    $consent = Read-Host '  Install now? [Y/n]'
    if ($consent -ne '' -and $consent -notmatch '^[Yy]') {
        Write-Host ''
        Write-Host '  Cancelled. Exiting.' -ForegroundColor DarkGray
        Write-Host ''
        exit 0
    }

    Write-Host ''

    # ── Install each module ───────────────────────────────────────────────────

    foreach ($mod in $toInstall) {
        $label = if ($mod.RequiredVersion) {
            "$($mod.Name) v$($mod.RequiredVersion)"
        } else {
            "$($mod.Name) (latest)"
        }

        Write-Host "  Installing $label ..." -ForegroundColor Cyan -NoNewline

        $installParams = @{
            Name        = $mod.Name
            Scope       = 'CurrentUser'
            Repository  = 'PSGallery'
            Force       = $true
            ErrorAction = 'Stop'
        }
        if ($mod.RequiredVersion) {
            $installParams['RequiredVersion'] = $mod.RequiredVersion
        }

        try {
            Install-Module @installParams
            Write-Host '  done.' -ForegroundColor Green
        } catch {
            Write-Host '  FAILED.' -ForegroundColor Red
            Write-Host ''
            Write-Host "  Error installing $($mod.Name):" -ForegroundColor Red
            Write-Host "  $($_.Exception.Message)" -ForegroundColor Red
            Write-Host ''
            Write-Host '  Please install it manually and re-run:' -ForegroundColor Yellow

            $manualCmd = if ($mod.RequiredVersion) {
                "Install-Module -Name $($mod.Name) -RequiredVersion $($mod.RequiredVersion) -Scope CurrentUser"
            } else {
                "Install-Module -Name $($mod.Name) -Scope CurrentUser"
            }
            Write-Host "    $manualCmd" -ForegroundColor DarkGray
            Write-Host ''
            exit 1
        }
    }

    # ── Restart notice ────────────────────────────────────────────────────────

    Write-Host ''
    Write-Host '  ──────────────────────────────────────────────────────────────────' -ForegroundColor DarkGray
    Write-Host '  All modules installed successfully.' -ForegroundColor Green
    Write-Host ''
    Write-Host '  PowerShell must be restarted before the new modules can be loaded.' -ForegroundColor Yellow
    Write-Host '  Please close this terminal and re-run the script.' -ForegroundColor Yellow
    Write-Host ''
    exit 0
}

# ══════════════════════════════════════════════════════════════════════════════
# SECTION 3 — Spectre.Console loader
# ══════════════════════════════════════════════════════════════════════════════

function Initialize-Spectre {
    <#
    .SYNOPSIS
        Locates Spectre.Console.dll inside the PwshSpectreConsole module directory
        and loads it with Add-Type. Safe to call multiple times — skips loading if
        the assembly is already in the AppDomain.

        We use the raw [Spectre.Console.*] .NET types directly throughout this
        script. PwshSpectreConsole wrapper cmdlets are never called.
    #>

    # Guard: skip if already loaded (avoids 'type already exists' error).
    $alreadyLoaded = [System.AppDomain]::CurrentDomain.GetAssemblies() |
        Where-Object { $_.GetName().Name -eq 'Spectre.Console' }
    if ($alreadyLoaded) { return }

    # Locate the module.
    $spectreModule = Get-Module -ListAvailable PwshSpectreConsole |
        Sort-Object Version -Descending |
        Select-Object -First 1

    if (-not $spectreModule) {
        throw 'PwshSpectreConsole module not found. Re-run the script to trigger the installation check.'
    }

    # Find the DLL recursively — its exact sub-path varies between module versions.
    $dllPath = Get-ChildItem -Path $spectreModule.ModuleBase `
                             -Filter 'Spectre.Console.dll' `
                             -Recurse `
                             -ErrorAction SilentlyContinue |
        Select-Object -ExpandProperty FullName -First 1

    if (-not $dllPath) {
        throw "Spectre.Console.dll not found inside PwshSpectreConsole at '$($spectreModule.ModuleBase)'. Try: Uninstall-Module PwshSpectreConsole -AllVersions; then re-run."
    }

    Add-Type -Path $dllPath -ErrorAction Stop
}

# ══════════════════════════════════════════════════════════════════════════════
# SECTION 4 — Logging infrastructure
# ══════════════════════════════════════════════════════════════════════════════

function New-LogFolder {
    <#
    .SYNOPSIS
        Creates ./logs/YYYY-MM-DD_HH-mm-ss_<safeUpn>/ next to the script file
        and stores the path in $Ctx.logDir.

        UPN is sanitised for filesystem safety: anything outside [a-zA-Z0-9._-]
        is replaced with underscore. The original UPN is preserved in audit.json.
    #>
    param([Parameter(Mandatory)] [PSCustomObject] $Ctx)

    $scriptDir  = if ($PSScriptRoot) { $PSScriptRoot } else { $PWD.Path }
    $logsRoot   = Join-Path $scriptDir 'logs'

    $safeUpn    = $Ctx.target.upn -replace '[^a-zA-Z0-9._-]', '_'
    $timestamp  = [datetime]::Now.ToString('yyyy-MM-dd_HH-mm-ss')
    $logDir     = Join-Path $logsRoot "${timestamp}_${safeUpn}"

    New-Item -ItemType Directory -Path $logDir -Force -ErrorAction Stop | Out-Null

    $Ctx.logDir = $logDir
    [Spectre.Console.AnsiConsole]::MarkupLine(
        "[grey]Log folder: $([Spectre.Console.Markup]::Escape($logDir))[/]"
    )
}

function New-AuditLog {
    <#
    .SYNOPSIS
        Initialises $Ctx.auditLog with the full audit.json schema (section 8).
        Must be called after New-LogFolder, after user selection, and after
        Show-DryRunPrompt so that dryRun, flow, target, and delegateTarget are set.

        The webhook URL is read from $env:ITOPS_WEBHOOK_URL here so it is
        captured at run-start. Token values are never written to any field.
    #>
    param([Parameter(Mandatory)] [PSCustomObject] $Ctx)

    $runId     = [Guid]::NewGuid().ToString()
    $Ctx.runId = $runId

    $webhookUrl        = $env:ITOPS_WEBHOOK_URL
    $webhookConfigured = -not [string]::IsNullOrWhiteSpace($webhookUrl)

    $Ctx.auditLog = [PSCustomObject]@{
        schemaVersion = '1.0'
        runId         = $runId
        tool          = [PSCustomObject]@{
            name    = $script:TOOL_NAME
            version = $script:TOOL_VERSION
        }
        startedAt   = [datetime]::UtcNow.ToString('o')
        completedAt = $null
        durationMs  = $null
        dryRun      = $Ctx.dryRun
        flow        = $Ctx.flow
        initiator   = [PSCustomObject]@{
            upn         = $Ctx.adminUpn
            displayName = $Ctx.adminName
            tenantId    = $Ctx.tenantId
            tenantName  = $Ctx.tenantName
        }
        target      = [PSCustomObject]@{
            upn         = $Ctx.target.upn
            id          = $Ctx.target.id
            displayName = $Ctx.target.displayName
            manager     = $Ctx.target.manager
            department  = $Ctx.target.department
        }
        delegateTarget = if ($Ctx.delegateTarget) {
            [PSCustomObject]@{
                upn         = $Ctx.delegateTarget.upn
                id          = $Ctx.delegateTarget.id
                displayName = $Ctx.delegateTarget.displayName
            }
        } else { $null }
        metadataSnapshot = [PSCustomObject]@{
            groups     = [System.Collections.Generic.List[object]]::new()
            licenses   = [System.Collections.Generic.List[object]]::new()
            adminRoles = [System.Collections.Generic.List[object]]::new()
            mfaMethods = [System.Collections.Generic.List[object]]::new()
            mailbox    = $null
        }
        steps   = [System.Collections.Generic.List[object]]::new()
        summary = $null
        webhook = [PSCustomObject]@{
            configured   = $webhookConfigured
            # Store URL only if configured — never log tokens or auth headers.
            url          = if ($webhookConfigured) { $webhookUrl } else { $null }
            delivered    = $false
            responseCode = $null
            deliveredAt  = $null
        }
    }
}

function New-StepResult {
    <#
    .SYNOPSIS
        Creates a step-result object matching the schema in spec section 7.
        details.items is a List[object] so per-item operations (group removal,
        MFA method removal, etc.) can .Add() without PS array reassignment.
    #>
    param(
        [Parameter(Mandatory)] [int]    $StepNumber,
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [bool]   $Critical
    )

    return [PSCustomObject]@{
        stepNumber  = $StepNumber
        name        = $Name
        status      = 'pending'    # pending | success | failure | skipped | partial
        critical    = $Critical
        startedAt   = $null
        completedAt = $null
        durationMs  = $null
        error       = $null
        details     = [PSCustomObject]@{
            # Pre-initialised as List so individual step functions can .Add() items.
            items = [System.Collections.Generic.List[object]]::new()
        }
    }
}

function Write-AuditLog {
    <#
    .SYNOPSIS
        Serialises $Ctx.auditLog to audit.json. Safe to call multiple times —
        each call overwrites the previous snapshot. -Depth 20 ensures nested
        objects (step details, group lists, etc.) are fully serialised.
    #>
    param([Parameter(Mandatory)] [PSCustomObject] $Ctx)

    if (-not $Ctx.logDir) { return }

    $auditPath = Join-Path $Ctx.logDir 'audit.json'
    $Ctx.auditLog |
        ConvertTo-Json -Depth 20 |
        Set-Content -Path $auditPath -Encoding UTF8 -ErrorAction Stop
}

function Update-AuditSummary {
    <#
    .SYNOPSIS
        Computes the run summary (counts, overall status) and stamps completedAt.
        Call once, after all steps complete and before the final Write-AuditLog.
    #>
    param([Parameter(Mandatory)] [PSCustomObject] $Ctx)

    $steps     = $Ctx.auditLog.steps
    $succeeded = @($steps | Where-Object { $_.status -eq 'success' }).Count
    $failed    = @($steps | Where-Object { $_.status -eq 'failure' }).Count
    $skipped   = @($steps | Where-Object { $_.status -eq 'skipped'  }).Count
    $partial   = @($steps | Where-Object { $_.status -eq 'partial'  }).Count

    $overallStatus = if ($Ctx.haltFlow -and $failed -gt 0) {
        'halted'
    } elseif ($failed -gt 0 -or $partial -gt 0) {
        'completed_with_errors'
    } else {
        'success'
    }

    $completedAt = [datetime]::UtcNow
    $startedAt   = [datetime]::Parse($Ctx.auditLog.startedAt)

    $Ctx.auditLog.completedAt = $completedAt.ToString('o')
    $Ctx.auditLog.durationMs  = ($completedAt - $startedAt).TotalMilliseconds
    $Ctx.auditLog.summary     = [PSCustomObject]@{
        totalSteps    = $steps.Count
        succeeded     = $succeeded
        failed        = $failed
        skipped       = $skipped
        partial       = $partial
        overallStatus = $overallStatus
    }
}

function Start-RunTranscript {
    <#
    .SYNOPSIS
        Starts a PowerShell transcript to console.log inside the run's log folder.
        Per Option A (agreed with user): transcript covers flow execution only,
        not the auth/prereq phase. Spectre ANSI codes will appear in the log.
    #>
    param([Parameter(Mandatory)] [string] $LogDir)

    $transcriptPath = Join-Path $LogDir 'console.log'
    Start-Transcript -Path $transcriptPath -ErrorAction Stop | Out-Null
}

function Stop-RunTranscript {
    # Best-effort — no-op if transcript was never started or already stopped.
    try { Stop-Transcript -ErrorAction SilentlyContinue } catch {}
}

# ══════════════════════════════════════════════════════════════════════════════
# SECTION 5 — Spectre rendering helpers
# ══════════════════════════════════════════════════════════════════════════════

function Show-TitleBanner {
    <#
    .SYNOPSIS
        Renders the tool name + version as a full-width cyan Rule at the top of
        the screen. Call once after Initialize-Spectre succeeds.
    #>
    [Spectre.Console.AnsiConsole]::WriteLine('')
    $rule = [Spectre.Console.Rule]::new(
        "[cyan bold] $([Spectre.Console.Markup]::Escape($script:TOOL_NAME)) v$($script:TOOL_VERSION) [/]"
    )
    $rule.Style = [Spectre.Console.Style]::new([Spectre.Console.Color]::Cyan1)
    [Spectre.Console.AnsiConsole]::Write($rule)
    [Spectre.Console.AnsiConsole]::WriteLine('')
}

function Show-SpectreRule {
    <#
    .SYNOPSIS
        Renders a full-width horizontal rule, optionally with a centered title.
        Used as a section divider between logical blocks.
    #>
    param(
        [Parameter()] [string] $Title = '',
        [Parameter()] [Spectre.Console.Color] $Color = [Spectre.Console.Color]::Grey
    )

    $ruleTitle = if ($Title) {
        " $([Spectre.Console.Markup]::Escape($Title)) "
    } else {
        ''
    }

    $rule = [Spectre.Console.Rule]::new($ruleTitle)
    $rule.Style = [Spectre.Console.Style]::new($Color)
    [Spectre.Console.AnsiConsole]::Write($rule)
}

function Show-StepLine {
    <#
    .SYNOPSIS
        Prints one line per step showing its outcome, matching the spec format:
          [N/M] Step name... ✓ (1.2s)
          [N/M] Step name... ✗ FAILED — <message>
          [N/M] Step name... ⚠ PARTIAL (0.9s)
          [N/M] Step name... ↷ SKIPPED

        Called from Invoke-Flow's finally block after each step completes.
    #>
    param(
        [Parameter(Mandatory)] [PSCustomObject] $Result,
        [Parameter(Mandatory)] [int]            $TotalSteps
    )

    $prefix = "[grey][[$($Result.stepNumber)/$TotalSteps]][/] $([Spectre.Console.Markup]::Escape($Result.name))..."

    $durStr = if ($null -ne $Result.durationMs) {
        " ([grey]$([math]::Round($Result.durationMs / 1000, 1))s[/])"
    } else { '' }

    $statusPart = switch ($Result.status) {
        'success' { "[green]✓[/]$durStr" }
        'failure' {
            $errSummary = if ($Result.error -and $Result.error.message) {
                " — $([Spectre.Console.Markup]::Escape(
                    # Truncate long messages so the line stays readable.
                    ($Result.error.message -replace "`n.*", '').Substring(
                        0, [math]::Min($Result.error.message.Length, 80)
                    )
                ))"
            } else { '' }
            "[red]✗ FAILED$errSummary[/]$durStr"
        }
        'partial' { "[yellow]⚠ PARTIAL[/]$durStr" }
        'skipped' { '[grey]↷ SKIPPED[/]' }
        default   { "[grey]($($Result.status))[/]" }
    }

    [Spectre.Console.AnsiConsole]::MarkupLine("  $prefix  $statusPart")
}

# Show-FinalSummary — implemented in chunk (k).

# ══════════════════════════════════════════════════════════════════════════════
# SECTION 6 — Webhook poster
# ══════════════════════════════════════════════════════════════════════════════

function Send-Webhook {
    <#
    .SYNOPSIS
        POSTs the in-memory audit log (as JSON) to $env:ITOPS_WEBHOOK_URL.
        Single attempt, 10-second timeout, no retry. Updates webhook delivery
        fields in $Ctx.auditLog so a subsequent Write-AuditLog captures the result.

        If ITOPS_WEBHOOK_URL is unset: silently skipped (audit-log-only run).
        On any failure: logs to console, marks webhook.delivered = false, does
        NOT halt the run — local audit.json is the source of truth.
    #>
    param([Parameter(Mandatory)] [PSCustomObject] $Ctx)

    if (-not $Ctx.auditLog.webhook.configured) {
        [Spectre.Console.AnsiConsole]::MarkupLine(
            '[grey]ITOPS_WEBHOOK_URL not set — skipping webhook.[/]'
        )
        return
    }

    $url = $Ctx.auditLog.webhook.url
    [Spectre.Console.AnsiConsole]::MarkupLine('[cyan]Sending webhook ...[/]')

    try {
        $body = $Ctx.auditLog | ConvertTo-Json -Depth 20

        $response = Invoke-WebRequest `
            -Uri         $url `
            -Method      POST `
            -Body        $body `
            -ContentType 'application/json' `
            -TimeoutSec  10 `
            -ErrorAction Stop

        $Ctx.auditLog.webhook.delivered    = $true
        $Ctx.auditLog.webhook.responseCode = [int]$response.StatusCode
        $Ctx.auditLog.webhook.deliveredAt  = [datetime]::UtcNow.ToString('o')

        [Spectre.Console.AnsiConsole]::MarkupLine(
            "[green]Webhook delivered (HTTP $($response.StatusCode)).[/]"
        )
    } catch {
        # In PowerShell 7, Invoke-WebRequest throws HttpResponseException for
        # 4xx/5xx. For network errors, the exception has no Response property.
        $statusCode = if ($_.Exception.Response) {
            [int]$_.Exception.Response.StatusCode
        } else { $null }

        $Ctx.auditLog.webhook.delivered    = $false
        $Ctx.auditLog.webhook.responseCode = $statusCode

        $errMsg = if ($statusCode) {
            "HTTP $statusCode — $([Spectre.Console.Markup]::Escape($_.Exception.Message))"
        } else {
            [Spectre.Console.Markup]::Escape($_.Exception.Message)
        }

        [Spectre.Console.AnsiConsole]::MarkupLine("[yellow]Webhook delivery failed: $errMsg[/]")
        [Spectre.Console.AnsiConsole]::MarkupLine(
            '[grey]Local audit.json is the source of truth. Run is complete.[/]'
        )
        # Per spec: do NOT halt, do NOT retry.
    }
}

# ══════════════════════════════════════════════════════════════════════════════
# SECTION 7 — Run context + Auth functions
# ══════════════════════════════════════════════════════════════════════════════

function New-RunContext {
    <#
    .SYNOPSIS
        Creates the single context object that threads through the entire run.
        All functions receive $Ctx and populate or read from it.
        Fields for later chunks are pre-initialised to $null / defaults here
        so Set-StrictMode never complains about missing properties.
    #>
    return [PSCustomObject]@{
        # ── Auth (populated in Connect-GraphSession / Connect-Exchange) ────
        adminUpn     = ''
        adminName    = ''     # same as UPN until enriched
        tenantId     = ''
        tenantName   = ''
        tenantDomain = ''     # the *.onmicrosoft.com initial domain

        # ── Flow selection (populated in chunk c) ──────────────────────────
        flow   = ''           # 'v1' | 'lite'
        dryRun = $false

        # ── User selection (populated in chunk d) ──────────────────────────
        target         = $null   # PSCustomObject: upn, id, displayName, ...
        delegateTarget = $null   # PSCustomObject: upn, id, displayName

        # ── Logging (populated in chunk e) ─────────────────────────────────
        runId    = ''
        logDir   = ''
        auditLog = $null

        # ── Runtime control ─────────────────────────────────────────────────
        startedAt = [datetime]::UtcNow
        haltFlow  = $false
    }
}

function Connect-GraphSession {
    <#
    .SYNOPSIS
        Opens a browser-based Microsoft Graph login, then populates $Ctx with
        the signed-in admin's UPN, tenant ID, tenant display name, and initial
        domain. Browser auth only — no device code, no -ClientId override.
    #>
    param([Parameter(Mandatory)] [PSCustomObject] $Ctx)

    [Spectre.Console.AnsiConsole]::WriteLine('')
    [Spectre.Console.AnsiConsole]::MarkupLine(
        '[cyan]Connecting to Microsoft Graph (a browser window will open) ...[/]'
    )

    # No -ClientId: uses Microsoft's default "Microsoft Graph Command Line Tools"
    # app (14d82eec-204b-4c2f-b7e8-296a70dab67e) which is the correct behaviour.
    # No -UseDeviceCode: browser auth only, always.
    Connect-MgGraph -Scopes $script:GRAPH_SCOPES -ErrorAction Stop | Out-Null

    $mgCtx        = Get-MgContext
    $Ctx.adminUpn = $mgCtx.Account
    $Ctx.adminName = $mgCtx.Account   # display name not in MgContext; UPN used
    $Ctx.tenantId  = $mgCtx.TenantId

    # Fetch organisation display name and initial domain via Graph.
    # Organization.Read.All scope (in our list) is required for this call.
    $org = Get-MgOrganization | Select-Object -First 1

    $Ctx.tenantName = $org.DisplayName

    # The initial domain is always *.onmicrosoft.com and has IsInitial = $true.
    $initialDomain = $org.VerifiedDomains |
        Where-Object { $_.IsInitial -eq $true } |
        Select-Object -ExpandProperty Name -First 1

    if (-not $initialDomain) {
        # Fallback: any *.onmicrosoft.com domain.
        $initialDomain = $org.VerifiedDomains |
            Where-Object { $_.Name -like '*.onmicrosoft.com' } |
            Select-Object -ExpandProperty Name -First 1
    }

    $Ctx.tenantDomain = if ($initialDomain) { $initialDomain } else { '(domain unavailable)' }

    [Spectre.Console.AnsiConsole]::MarkupLine('[green]Connected.[/]')
}

function Confirm-Tenant {
    <#
    .SYNOPSIS
        Renders a Spectre Panel showing the signed-in admin and tenant details,
        then requires the admin to type "y" before proceeding. Anything else
        exits cleanly (which triggers Disconnect-All via Main's finally block).
    #>
    param([Parameter(Mandatory)] [PSCustomObject] $Ctx)

    # Escape all values before embedding in markup — UPNs can contain characters
    # that Spectre would misparse as markup tags (e.g. brackets in display names).
    $safeUpn    = [Spectre.Console.Markup]::Escape($Ctx.adminUpn)
    $safeName   = [Spectre.Console.Markup]::Escape($Ctx.tenantName)
    $safeDomain = [Spectre.Console.Markup]::Escape($Ctx.tenantDomain)
    $safeId     = [Spectre.Console.Markup]::Escape($Ctx.tenantId)

    $content = (
        "[white]Admin:[/]   [green]$safeUpn[/]`n" +
        "[white]Tenant:[/]  [green]$safeName[/]`n" +
        "         [blue]$safeDomain[/]`n" +
        "         [grey](id: $safeId)[/]"
    )

    $panel = [Spectre.Console.Panel]::new($content)
    $panel.Header      = [Spectre.Console.PanelHeader]::new(' Signed In ')
    $panel.Border      = [Spectre.Console.BoxBorder]::Rounded
    $panel.BorderStyle = [Spectre.Console.Style]::new([Spectre.Console.Color]::Cyan1)
    $panel.Padding     = [Spectre.Console.Padding]::new(2, 1, 2, 1)

    [Spectre.Console.AnsiConsole]::WriteLine('')
    [Spectre.Console.AnsiConsole]::Write($panel)
    [Spectre.Console.AnsiConsole]::WriteLine('')

    $answer = Read-Host 'Is this the correct tenant? [y/N]'
    if ($answer -notmatch '^[Yy]$') {
        [Spectre.Console.AnsiConsole]::WriteLine('')
        [Spectre.Console.AnsiConsole]::MarkupLine('[yellow]Cancelled by user.[/]')
        [Spectre.Console.AnsiConsole]::WriteLine('')
        exit 0   # triggers finally → Disconnect-All
    }
}

function Connect-Exchange {
    <#
    .SYNOPSIS
        Opens a second browser-based login for Exchange Online (separate auth
        context from Graph). Hints the admin UPN in the console so they know
        which account to sign in with.
    #>
    param([Parameter(Mandatory)] [PSCustomObject] $Ctx)

    [Spectre.Console.AnsiConsole]::WriteLine('')
    [Spectre.Console.AnsiConsole]::MarkupLine(
        '[cyan]Connecting to Exchange Online (a browser window will open) ...[/]'
    )
    [Spectre.Console.AnsiConsole]::MarkupLine(
        "[grey]Sign in with the same account: [/][white]$([Spectre.Console.Markup]::Escape($Ctx.adminUpn))[/]"
    )

    # -ShowBanner:$false suppresses the EXO version banner.
    # No -UserPrincipalName: pre-filling is optional and the spec does not
    # hardcode any account identifiers.
    Connect-ExchangeOnline -ShowBanner:$false -ErrorAction Stop

    [Spectre.Console.AnsiConsole]::MarkupLine('[green]Connected.[/]')
}

function Disconnect-All {
    <#
    .SYNOPSIS
        Best-effort teardown of both Graph and Exchange sessions. Called from
        Main's finally block so it always runs — even after exit / throw.
        Errors are suppressed: a cleanup failure must not mask earlier errors.
    #>
    try { Disconnect-MgGraph -ErrorAction SilentlyContinue } catch {}
    try { Disconnect-ExchangeOnline -Confirm:$false -ErrorAction SilentlyContinue } catch {}
}

# ══════════════════════════════════════════════════════════════════════════════
# SECTION 8 — User picker
# ══════════════════════════════════════════════════════════════════════════════

function Select-User {
    <#
    .SYNOPSIS
        Fetches users from Graph and presents them in an Out-ConsoleGridView picker.
        Returns a PSCustomObject with the selected user's details (including manager),
        or $null if the admin pressed Escape without selecting.

    .PARAMETER Title
        The title shown at the top of the grid window.

    .PARAMETER ExcludeUpns
        List of UPNs to exclude from the picker — used when selecting the delegate
        target to prevent selecting the same user as the offboard target.
    #>
    param(
        [Parameter(Mandatory)] [string]   $Title,
        [Parameter()]          [string[]] $ExcludeUpns = @()
    )

    [Spectre.Console.AnsiConsole]::WriteLine('')
    [Spectre.Console.AnsiConsole]::MarkupLine('[cyan]Loading user list from Microsoft Graph ...[/]')

    # Fetch all users with the fields we need. -Top 999 sets the page size;
    # -All ensures all pages are retrieved for tenants with > 999 users.
    $rawUsers = Get-MgUser `
        -All `
        -Property 'Id,DisplayName,UserPrincipalName,Mail,JobTitle,Department' `
        -Top 999 `
        -ErrorAction Stop

    if (-not $rawUsers) {
        [Spectre.Console.AnsiConsole]::MarkupLine('[red]No users returned from Microsoft Graph.[/]')
        return $null
    }

    # Build a UPN → raw-object index for O(1) lookup after grid selection.
    $userIndex = @{}
    foreach ($u in $rawUsers) {
        if ($u.UserPrincipalName) {
            $userIndex[$u.UserPrincipalName] = $u
        }
    }

    # Project to display-only objects (clean column set for the grid).
    # Id intentionally excluded — admins filter by name/department, not GUID.
    $displayUsers = $rawUsers |
        Where-Object { $_.UserPrincipalName -notin $ExcludeUpns } |
        Select-Object `
            @{ N = 'Display Name'; E = { $_.DisplayName } },
            @{ N = 'UPN';         E = { $_.UserPrincipalName } },
            @{ N = 'Department';  E = { $_.Department } },
            @{ N = 'Job Title';   E = { $_.JobTitle } },
            @{ N = 'Mail';        E = { $_.Mail } } |
        Sort-Object 'Display Name'

    if (-not $displayUsers) {
        [Spectre.Console.AnsiConsole]::MarkupLine('[red]No users available after applying exclusions.[/]')
        return $null
    }

    [Spectre.Console.AnsiConsole]::MarkupLine(
        "[grey]  $($displayUsers.Count) user(s) loaded. Use arrow keys to navigate, type to filter, Enter to select, Escape to cancel.[/]"
    )

    # Present the grid — returns the selected display object, or $null on Escape.
    $selected = $displayUsers | Out-ConsoleGridView -Title $Title -OutputMode Single

    if (-not $selected) {
        return $null   # Admin pressed Escape — caller handles gracefully.
    }

    # Look up the raw Graph object by UPN to get Id and any other full fields.
    $rawUser = $userIndex[$selected.UPN]
    if (-not $rawUser) {
        # Shouldn't happen — UPN came from the same data set — but guard anyway.
        [Spectre.Console.AnsiConsole]::MarkupLine('[red]Could not resolve selected user — please try again.[/]')
        return $null
    }

    # Fetch manager (best-effort — not all users have a manager configured).
    $manager = $null
    try {
        $mgrObj = Get-MgUserManager -UserId $rawUser.Id -ErrorAction Stop
        $manager = [PSCustomObject]@{
            id          = $mgrObj.Id
            upn         = if ($mgrObj.AdditionalProperties.ContainsKey('userPrincipalName')) {
                              $mgrObj.AdditionalProperties['userPrincipalName']
                          } else { '' }
            displayName = if ($mgrObj.AdditionalProperties.ContainsKey('displayName')) {
                              $mgrObj.AdditionalProperties['displayName']
                          } else { '' }
        }
    } catch {
        # No manager set — leave $null. Non-fatal; metadata snapshot records this.
    }

    return [PSCustomObject]@{
        id          = $rawUser.Id
        upn         = $rawUser.UserPrincipalName
        displayName = $rawUser.DisplayName
        department  = $rawUser.Department
        jobTitle    = $rawUser.JobTitle
        mail        = $rawUser.Mail
        manager     = $manager
    }
}

# ══════════════════════════════════════════════════════════════════════════════
# SECTION 9 — Step implementations
# ══════════════════════════════════════════════════════════════════════════════

function Resolve-GraphProp {
    <#
    Safe accessor for Graph AdditionalProperties (Dictionary<string,object>).
    Returns $Default when the key is absent — avoids KeyNotFoundException
    that Dictionary's indexer throws on missing keys.
    #>
    param($Dict, [string] $Key, $Default = $null)
    if ($null -eq $Dict) { return $Default }
    if ($Dict.ContainsKey($Key)) { return $Dict[$Key] }
    return $Default
}

# ── Step 1 — Capture metadata snapshot ────────────────────────────────────────

function Invoke-StepCaptureMetadata {
    param(
        [Parameter(Mandatory)] [PSCustomObject] $Ctx,
        [Parameter(Mandatory)] [PSCustomObject] $Result
    )
    $uid = $Ctx.target.id
    $upn = $Ctx.target.upn

    # Groups (direct memberships only — transitive are not removable).
    $groups = Get-MgUserMemberOf -UserId $uid -All -ErrorAction Stop
    foreach ($g in $groups) {
        $ap = $g.AdditionalProperties
        $Ctx.auditLog.metadataSnapshot.groups.Add([PSCustomObject]@{
            id              = $g.Id
            displayName     = (Resolve-GraphProp $ap 'displayName'     '')
            odataType       = (Resolve-GraphProp $ap '@odata.type'      '')
            groupTypes      = (Resolve-GraphProp $ap 'groupTypes'       @())
            mailEnabled     = (Resolve-GraphProp $ap 'mailEnabled'      $false)
            securityEnabled = (Resolve-GraphProp $ap 'securityEnabled'  $false)
        })
    }

    # License assignments.
    $licenses = Get-MgUserLicenseDetail -UserId $uid -ErrorAction Stop
    foreach ($lic in $licenses) {
        $Ctx.auditLog.metadataSnapshot.licenses.Add([PSCustomObject]@{
            skuId         = $lic.SkuId.ToString()
            skuPartNumber = $lic.SkuPartNumber
        })
    }

    # Admin role assignments — wrapped in try/catch because CommandNotFoundException
    # (module not yet auto-loaded) is thrown before -ErrorAction SilentlyContinue
    # can suppress it under $ErrorActionPreference = 'Stop'.
    try {
        $roles = Get-MgRoleManagementDirectoryRoleAssignment `
            -Filter "principalId eq '$uid'" -ErrorAction Stop
        foreach ($role in $roles) {
            $Ctx.auditLog.metadataSnapshot.adminRoles.Add([PSCustomObject]@{
                assignmentId     = $role.Id
                roleDefinitionId = $role.RoleDefinitionId
                directoryScopeId = $role.DirectoryScopeId
            })
        }
    } catch {
        # Cmdlet unavailable or insufficient permissions — adminRoles left empty in snapshot.
    }

    # MFA methods (base list — type in @odata.type).
    try {
        $mfaMethods = Get-MgUserAuthenticationMethod -UserId $uid -ErrorAction Stop
        foreach ($m in $mfaMethods) {
            $Ctx.auditLog.metadataSnapshot.mfaMethods.Add([PSCustomObject]@{
                id   = $m.Id
                type = (Resolve-GraphProp $m.AdditionalProperties '@odata.type' '')
            })
        }
    } catch {
        # Cmdlet unavailable or insufficient permissions — mfaMethods left empty in snapshot.
    }

    # Mailbox (best-effort — not all accounts have an Exchange mailbox).
    try {
        $mbx = Get-Mailbox -Identity $upn -ErrorAction Stop
        $Ctx.auditLog.metadataSnapshot.mailbox = [PSCustomObject]@{
            displayName            = $mbx.DisplayName
            primarySmtpAddress     = $mbx.PrimarySmtpAddress
            recipientTypeDetails   = $mbx.RecipientTypeDetails.ToString()
            hiddenFromAddressLists = $mbx.HiddenFromAddressListsEnabled
            retainDeletedItemsFor  = $mbx.RetainDeletedItemsFor.ToString()
            litigationHoldEnabled  = $mbx.LitigationHoldEnabled
        }
    } catch {
        $Ctx.auditLog.metadataSnapshot.mailbox = [PSCustomObject]@{
            error = $_.Exception.Message
        }
    }

    $Result.details = [PSCustomObject]@{
        items      = [System.Collections.Generic.List[object]]::new()
        groupCount = $Ctx.auditLog.metadataSnapshot.groups.Count
        licenseCount = $Ctx.auditLog.metadataSnapshot.licenses.Count
        roleCount  = $Ctx.auditLog.metadataSnapshot.adminRoles.Count
        mfaCount   = $Ctx.auditLog.metadataSnapshot.mfaMethods.Count
    }
    $Result.status = 'success'
}

# ── Step 2 — Disable sign-in ───────────────────────────────────────────────────

function Invoke-StepDisableSignIn {
    param(
        [Parameter(Mandatory)] [PSCustomObject] $Ctx,
        [Parameter(Mandatory)] [PSCustomObject] $Result
    )
    if (-not $Ctx.dryRun) {
        Update-MgUser -UserId $Ctx.target.id -AccountEnabled:$false -ErrorAction Stop
    }
    $Result.status = 'success'
}

# ── Step 3 — Revoke active sessions ───────────────────────────────────────────

function Invoke-StepRevokeSessions {
    param(
        [Parameter(Mandatory)] [PSCustomObject] $Ctx,
        [Parameter(Mandatory)] [PSCustomObject] $Result
    )
    if (-not $Ctx.dryRun) {
        # Revoke-MgUserSignInSession name varies across Graph SDK versions and may
        # not exist in all installs. Use the stable REST endpoint directly.
        Invoke-MgGraphRequest `
            -Method POST `
            -Uri    "v1.0/users/$($Ctx.target.id)/revokeSignInSessions" `
            -ErrorAction Stop | Out-Null
    }
    $Result.status = 'success'
}

# ── Step 4 / 5 — Remove all MFA methods ────────────────────────────────────────

function Invoke-StepRemoveMfaMethods {
    param(
        [Parameter(Mandatory)] [PSCustomObject] $Ctx,
        [Parameter(Mandatory)] [PSCustomObject] $Result
    )
    $uid = $Ctx.target.id

    # Dispatch table — one entry per removable MFA method type.
    # Password method is deliberately omitted: it cannot be removed via Graph.
    $methodTypes = @(
        @{
            Label    = 'Phone'
            GetFn    = { param($u) Get-MgUserAuthenticationPhoneMethod `
                            -UserId $u -All -ErrorAction SilentlyContinue }
            RemoveFn = { param($u, $id) Remove-MgUserAuthenticationPhoneMethod `
                            -UserId $u -PhoneAuthenticationMethodId $id -ErrorAction Stop }
        }
        @{
            Label    = 'MicrosoftAuthenticator'
            GetFn    = { param($u) Get-MgUserAuthenticationMicrosoftAuthenticatorMethod `
                            -UserId $u -All -ErrorAction SilentlyContinue }
            RemoveFn = { param($u, $id) Remove-MgUserAuthenticationMicrosoftAuthenticatorMethod `
                            -UserId $u -MicrosoftAuthenticatorAuthenticationMethodId $id -ErrorAction Stop }
        }
        @{
            Label    = 'Fido2'
            GetFn    = { param($u) Get-MgUserAuthenticationFido2Method `
                            -UserId $u -All -ErrorAction SilentlyContinue }
            RemoveFn = { param($u, $id) Remove-MgUserAuthenticationFido2Method `
                            -UserId $u -Fido2AuthenticationMethodId $id -ErrorAction Stop }
        }
        @{
            Label    = 'SoftwareOath'
            GetFn    = { param($u) Get-MgUserAuthenticationSoftwareOathMethod `
                            -UserId $u -All -ErrorAction SilentlyContinue }
            RemoveFn = { param($u, $id) Remove-MgUserAuthenticationSoftwareOathMethod `
                            -UserId $u -SoftwareOathAuthenticationMethodId $id -ErrorAction Stop }
        }
        @{
            Label    = 'Email'
            GetFn    = { param($u) Get-MgUserAuthenticationEmailMethod `
                            -UserId $u -All -ErrorAction SilentlyContinue }
            RemoveFn = { param($u, $id) Remove-MgUserAuthenticationEmailMethod `
                            -UserId $u -EmailAuthenticationMethodId $id -ErrorAction Stop }
        }
        @{
            Label    = 'TemporaryAccessPass'
            GetFn    = { param($u) Get-MgUserAuthenticationTemporaryAccessPassMethod `
                            -UserId $u -All -ErrorAction SilentlyContinue }
            RemoveFn = { param($u, $id) Remove-MgUserAuthenticationTemporaryAccessPassMethod `
                            -UserId $u -TemporaryAccessPassAuthenticationMethodId $id -ErrorAction Stop }
        }
        @{
            Label    = 'WindowsHelloForBusiness'
            GetFn    = { param($u) Get-MgUserAuthenticationWindowsHelloForBusinessMethod `
                            -UserId $u -All -ErrorAction SilentlyContinue }
            RemoveFn = { param($u, $id) Remove-MgUserAuthenticationWindowsHelloForBusinessMethod `
                            -UserId $u -WindowsHelloForBusinessAuthenticationMethodId $id -ErrorAction Stop }
        }
    )

    $anyFailed = $false

    foreach ($mt in $methodTypes) {
        $methods = & $mt.GetFn $uid
        if (-not $methods) { continue }

        foreach ($method in $methods) {
            $itemStatus = 'success'
            $itemError  = $null
            try {
                if (-not $Ctx.dryRun) {
                    & $mt.RemoveFn $uid $method.Id
                } else {
                    $itemStatus = 'dry-run'
                }
            } catch {
                $itemStatus = 'failed'
                $itemError  = $_.Exception.Message
                $anyFailed  = $true
            }
            $Result.details.items.Add([PSCustomObject]@{
                type   = $mt.Label
                id     = $method.Id
                status = $itemStatus
                error  = $itemError
            })
        }
    }

    $Result.status = if ($anyFailed) { 'partial' } else { 'success' }
}

# ── Step 5 / 7 — Hide from GAL ────────────────────────────────────────────────

function Invoke-StepHideFromGal {
    param(
        [Parameter(Mandatory)] [PSCustomObject] $Ctx,
        [Parameter(Mandatory)] [PSCustomObject] $Result
    )
    if (-not $Ctx.dryRun) {
        Set-Mailbox -Identity $Ctx.target.upn -HiddenFromAddressListsEnabled $true -ErrorAction Stop
    }
    $Result.status = 'success'
}

# ── Step 4 — Remove from admin roles ──────────────────────────────────────────

function Invoke-StepRemoveAdminRoles {
    param(
        [Parameter(Mandatory)] [PSCustomObject] $Ctx,
        [Parameter(Mandatory)] [PSCustomObject] $Result
    )
    $roles = $Ctx.auditLog.metadataSnapshot.adminRoles

    if ($roles.Count -eq 0) {
        $Result.status = 'success'
        return
    }

    $anyFailed = $false

    foreach ($role in $roles) {
        $itemStatus = 'success'
        $itemError  = $null
        try {
            if (-not $Ctx.dryRun) {
                Remove-MgRoleManagementDirectoryRoleAssignment `
                    -UnifiedRoleAssignmentId $role.assignmentId `
                    -ErrorAction Stop
            } else {
                $itemStatus = 'dry-run'
            }
        } catch {
            $itemStatus = 'failed'
            $itemError  = $_.Exception.Message
            $anyFailed  = $true
        }
        $Result.details.items.Add([PSCustomObject]@{
            assignmentId     = $role.assignmentId
            roleDefinitionId = $role.roleDefinitionId
            status           = $itemStatus
            error            = $itemError
        })
    }

    $Result.status = if ($anyFailed) { 'partial' } else { 'success' }
}

# ── Step 6 — Remove from all groups ───────────────────────────────────────────

function Invoke-StepRemoveGroupMemberships {
    param(
        [Parameter(Mandatory)] [PSCustomObject] $Ctx,
        [Parameter(Mandatory)] [PSCustomObject] $Result
    )
    $uid    = $Ctx.target.id
    $upn    = $Ctx.target.upn
    $groups = $Ctx.auditLog.metadataSnapshot.groups

    if ($groups.Count -eq 0) {
        $Result.status = 'success'
        return
    }

    $anyFailed = $false

    foreach ($group in $groups) {
        # Skip non-group directory objects (roles, devices) that may appear in memberOf.
        if ($group.odataType -ne '#microsoft.graph.group') { continue }

        $hasTypes  = ($group.groupTypes -is [System.Collections.IEnumerable]) -and
                     ($group.groupTypes -isnot [string])

        # Dynamic groups compute membership from a rule — members cannot be removed
        # manually (Graph returns Authorization_RequestDenied). They re-evaluate on
        # their own once the account is disabled, so record as skipped, not failed.
        $isDynamic = $hasTypes -and ($group.groupTypes -contains 'DynamicMembership')
        if ($isDynamic) {
            $Result.details.items.Add([PSCustomObject]@{
                groupId     = $group.id
                displayName = $group.displayName
                method      = 'Graph'
                status      = 'skipped'
                error       = $null
                reason      = 'dynamic membership — not manually removable'
            })
            continue
        }

        # M365 (Unified) groups are Graph-managed even though they are mail-enabled.
        # All other mail-enabled groups (DLs, mail-enabled security) use Exchange.
        $isUnified   = $hasTypes -and ($group.groupTypes -contains 'Unified')
        $useExchange = ($group.mailEnabled -eq $true) -and (-not $isUnified)

        $itemStatus = 'success'
        $itemError  = $null

        try {
            if ($Ctx.dryRun) {
                $itemStatus = 'dry-run'
            } elseif ($useExchange) {
                Remove-DistributionGroupMember `
                    -Identity $group.id `
                    -Member $upn `
                    -Confirm:$false `
                    -ErrorAction Stop
            } else {
                Remove-MgGroupMemberByRef `
                    -GroupId $group.id `
                    -DirectoryObjectId $uid `
                    -ErrorAction Stop
            }
        } catch {
            $itemStatus = 'failed'
            $itemError  = $_.Exception.Message
            $anyFailed  = $true
        }

        $Result.details.items.Add([PSCustomObject]@{
            groupId     = $group.id
            displayName = $group.displayName
            method      = if ($useExchange) { 'Exchange' } else { 'Graph' }
            status      = $itemStatus
            error       = $itemError
        })
    }

    $Result.status = if ($anyFailed) { 'partial' } else { 'success' }
}

# ── Step 9 — Convert mailbox to shared ────────────────────────────────────────

function Invoke-StepConvertMailboxToShared {
    param(
        [Parameter(Mandatory)] [PSCustomObject] $Ctx,
        [Parameter(Mandatory)] [PSCustomObject] $Result
    )
    if (-not $Ctx.dryRun) {
        Set-Mailbox -Identity $Ctx.target.upn -Type Shared -ErrorAction Stop
    }
    $Result.status = 'success'
}

# ── Step 10 — Delegate shared mailbox ─────────────────────────────────────────

function Invoke-StepDelegateMailbox {
    param(
        [Parameter(Mandatory)] [PSCustomObject] $Ctx,
        [Parameter(Mandatory)] [PSCustomObject] $Result
    )
    $targetUpn   = $Ctx.target.upn
    $delegateUpn = $Ctx.delegateTarget.upn
    $anyFailed   = $false

    # FullAccess — AutoMapping $true so the mailbox auto-appears in Outlook.
    try {
        if (-not $Ctx.dryRun) {
            Add-MailboxPermission `
                -Identity    $targetUpn `
                -User        $delegateUpn `
                -AccessRights FullAccess `
                -AutoMapping $true `
                -ErrorAction Stop | Out-Null
        }
        $Result.details.items.Add([PSCustomObject]@{
            permission = 'FullAccess'
            status     = if ($Ctx.dryRun) { 'dry-run' } else { 'granted' }
        })
    } catch {
        $anyFailed = $true
        $Result.details.items.Add([PSCustomObject]@{
            permission = 'FullAccess'
            status     = 'failed'
            error      = $_.Exception.Message
        })
    }

    # SendAs — allows delegate to send as the original user's address.
    try {
        if (-not $Ctx.dryRun) {
            Add-RecipientPermission `
                -Identity    $targetUpn `
                -Trustee     $delegateUpn `
                -AccessRights SendAs `
                -Confirm:$false `
                -ErrorAction Stop | Out-Null
        }
        $Result.details.items.Add([PSCustomObject]@{
            permission = 'SendAs'
            status     = if ($Ctx.dryRun) { 'dry-run' } else { 'granted' }
        })
    } catch {
        $anyFailed = $true
        $Result.details.items.Add([PSCustomObject]@{
            permission = 'SendAs'
            status     = 'failed'
            error      = $_.Exception.Message
        })
    }

    $Result.status = if ($anyFailed) { 'partial' } else { 'success' }
}

# ── Step 11 — Grant OneDrive access ───────────────────────────────────────────

function Invoke-StepGrantOneDriveAccess {
    param(
        [Parameter(Mandatory)] [PSCustomObject] $Ctx,
        [Parameter(Mandatory)] [PSCustomObject] $Result
    )
    # Verify the drive exists before attempting to share it. Users who have never
    # logged into OneDrive have no provisioned drive; the invite call would 404.
    $drive = Get-MgUserDrive -UserId $Ctx.target.id -ErrorAction SilentlyContinue
    if (-not $drive) {
        $Result.details = [PSCustomObject]@{
            items  = [System.Collections.Generic.List[object]]::new()
            skipped = $true
            reason  = "OneDrive not provisioned for $($Ctx.target.upn) — no action taken."
        }
        $Result.status = 'success'
        return
    }

    if (-not $Ctx.dryRun) {
        # New-MgDriveRootPermission does not exist in the current Microsoft.Graph.Files
        # module. The underlying REST call is stable and accessed via Invoke-MgGraphRequest.
        $body = @{
            recipients     = @(@{ email = $Ctx.delegateTarget.upn })
            requireSignIn  = $true
            sendInvitation = $false
            roles          = @('write')
        }
        Invoke-MgGraphRequest `
            -Method      POST `
            -Uri         "v1.0/users/$($Ctx.target.id)/drive/root/invite" `
            -Body        ($body | ConvertTo-Json -Depth 5) `
            -ContentType 'application/json' `
            -ErrorAction Stop | Out-Null
    }
    $Result.status = 'success'
}

# ── Step 12 — Remove all licenses ─────────────────────────────────────────────

function Invoke-StepRemoveLicenses {
    param(
        [Parameter(Mandatory)] [PSCustomObject] $Ctx,
        [Parameter(Mandatory)] [PSCustomObject] $Result
    )
    $uid      = $Ctx.target.id
    $licenses = $Ctx.auditLog.metadataSnapshot.licenses

    if ($licenses.Count -eq 0) {
        $Result.status = 'success'
        return
    }

    $anyFailed = $false

    # Remove per-license so individual failures are recorded separately.
    foreach ($lic in $licenses) {
        $itemStatus = 'success'
        $itemError  = $null
        try {
            if (-not $Ctx.dryRun) {
                Set-MgUserLicense `
                    -UserId         $uid `
                    -AddLicenses    @() `
                    -RemoveLicenses @([guid]$lic.skuId) `
                    -ErrorAction    Stop | Out-Null
            } else {
                $itemStatus = 'dry-run'
            }
        } catch {
            $itemStatus = 'failed'
            $itemError  = $_.Exception.Message
            $anyFailed  = $true
        }
        $Result.details.items.Add([PSCustomObject]@{
            skuId         = $lic.skuId
            skuPartNumber = $lic.skuPartNumber
            status        = $itemStatus
            error         = $itemError
        })
    }

    $Result.status = if ($anyFailed) { 'partial' } else { 'success' }
}

# ── Step 12 — Remove reporting manager ────────────────────────────────────────

function Invoke-StepRemoveManager {
    <#
    .SYNOPSIS
        Clears the target's manager relationship (DELETE /users/{id}/manager/$ref).
        The old manager is preserved in metadataSnapshot.manager for the audit trail.
        Runs last: Resolve-BatchDelegate and the metadata snapshot both read
        $Ctx.target.manager before the flow starts, so nothing downstream needs it.
    #>
    param(
        [Parameter(Mandatory)] [PSCustomObject] $Ctx,
        [Parameter(Mandatory)] [PSCustomObject] $Result
    )

    # No manager set — DELETE would 404 and record a false failure.
    if (-not $Ctx.target.manager) {
        $Result.status = 'success'
        return
    }

    if (-not $Ctx.dryRun) {
        Remove-MgUserManagerByRef -UserId $Ctx.target.id -Confirm:$false -ErrorAction Stop
    }
    $Result.status = 'success'
}

# ══════════════════════════════════════════════════════════════════════════════
# SECTION 10 — Flow definitions
# ══════════════════════════════════════════════════════════════════════════════
#
# Each step descriptor: [PSCustomObject]@{ Number; Name; Critical; Fn }
# Fn is a ScriptBlock invoked as: & $stepDef.Fn $Ctx $Result
# Critical = $true means the flow halts if this step fails.

$script:FLOW_LITE = @(
    [PSCustomObject]@{
        Number   = 1
        Name     = 'Capture user metadata snapshot'
        Critical = $true
        Fn       = { param($C, $R) Invoke-StepCaptureMetadata $C $R }
    }
    [PSCustomObject]@{
        Number   = 2
        Name     = 'Disable sign-in'
        Critical = $true
        Fn       = { param($C, $R) Invoke-StepDisableSignIn $C $R }
    }
    [PSCustomObject]@{
        Number   = 3
        Name     = 'Revoke all active sessions'
        Critical = $false
        Fn       = { param($C, $R) Invoke-StepRevokeSessions $C $R }
    }
    [PSCustomObject]@{
        Number   = 4
        Name     = 'Remove all MFA methods'
        Critical = $false
        Fn       = { param($C, $R) Invoke-StepRemoveMfaMethods $C $R }
    }
    [PSCustomObject]@{
        Number   = 5
        Name     = 'Hide from GAL'
        Critical = $false
        Fn       = { param($C, $R) Invoke-StepHideFromGal $C $R }
    }
    # Mailbox-retention step removed: org-wide 3650-day Purview retention applies
    # to all mailboxes by default, and RetainDeletedItemsFor caps at 30 days in EXO.
)

# Flow v1 — 12 steps. (Mailbox-retention step removed: org-wide 3650-day Purview
# retention applies by default, and RetainDeletedItemsFor caps at 30 days in EXO.)
$script:FLOW_V1 = @(
    [PSCustomObject]@{ Number = 1;  Name = 'Capture user metadata snapshot'; Critical = $true;  Fn = { param($C,$R) Invoke-StepCaptureMetadata       $C $R } }
    [PSCustomObject]@{ Number = 2;  Name = 'Disable sign-in';                Critical = $true;  Fn = { param($C,$R) Invoke-StepDisableSignIn           $C $R } }
    [PSCustomObject]@{ Number = 3;  Name = 'Revoke all active sessions';     Critical = $false; Fn = { param($C,$R) Invoke-StepRevokeSessions           $C $R } }
    [PSCustomObject]@{ Number = 4;  Name = 'Remove from admin roles';        Critical = $false; Fn = { param($C,$R) Invoke-StepRemoveAdminRoles         $C $R } }
    [PSCustomObject]@{ Number = 5;  Name = 'Remove all MFA methods';         Critical = $false; Fn = { param($C,$R) Invoke-StepRemoveMfaMethods          $C $R } }
    [PSCustomObject]@{ Number = 6;  Name = 'Remove from all groups';         Critical = $false; Fn = { param($C,$R) Invoke-StepRemoveGroupMemberships   $C $R } }
    [PSCustomObject]@{ Number = 7;  Name = 'Hide from GAL';                  Critical = $false; Fn = { param($C,$R) Invoke-StepHideFromGal              $C $R } }
    [PSCustomObject]@{ Number = 8;  Name = 'Convert mailbox to shared';      Critical = $true;  Fn = { param($C,$R) Invoke-StepConvertMailboxToShared    $C $R } }
    [PSCustomObject]@{ Number = 9;  Name = 'Delegate shared mailbox';        Critical = $false; Fn = { param($C,$R) Invoke-StepDelegateMailbox           $C $R } }
    [PSCustomObject]@{ Number = 10; Name = 'Grant OneDrive access to delegate'; Critical = $false; Fn = { param($C,$R) Invoke-StepGrantOneDriveAccess $C $R } }
    [PSCustomObject]@{ Number = 11; Name = 'Remove all licenses';            Critical = $false; Fn = { param($C,$R) Invoke-StepRemoveLicenses            $C $R } }
    [PSCustomObject]@{ Number = 12; Name = 'Remove reporting manager';       Critical = $false; Fn = { param($C,$R) Invoke-StepRemoveManager             $C $R } }
)

# ══════════════════════════════════════════════════════════════════════════════
# SECTION 11 — Orchestration
# ══════════════════════════════════════════════════════════════════════════════

function Invoke-Flow {
    <#
    .SYNOPSIS
        Executes every step in $FlowDef in order, using the try/catch/finally
        pattern from spec section 7. Handles halt propagation (critical failures
        skip all remaining steps). Updates $Ctx.auditLog.steps via .Add() as
        each step completes. Dry-run mode is enforced inside each step function.

        $FlowDef = array of [PSCustomObject]@{ Number; Name; Critical; Fn }
        where Fn is a ScriptBlock taking ($Ctx, $Result) and updating $Result.status.
    #>
    param(
        [Parameter(Mandatory)] [PSCustomObject] $Ctx,
        [Parameter(Mandatory)] [object[]]       $FlowDef
    )

    $totalSteps = $FlowDef.Count

    Show-SpectreRule -Title "Executing $($Ctx.flow.ToUpper()) flow" -Color ([Spectre.Console.Color]::Cyan1)
    [Spectre.Console.AnsiConsole]::WriteLine('')

    foreach ($stepDef in $FlowDef) {

        # ── Halt propagation: mark remaining steps skipped ───────────────────
        if ($Ctx.haltFlow) {
            $skipped           = New-StepResult -StepNumber $stepDef.Number -Name $stepDef.Name -Critical $stepDef.Critical
            $skipped.status    = 'skipped'
            $skipped.details   = [PSCustomObject]@{
                items  = [System.Collections.Generic.List[object]]::new()
                reason = 'previous critical step failed'
            }
            $Ctx.auditLog.steps.Add($skipped)
            Show-StepLine -Result $skipped -TotalSteps $totalSteps
            continue
        }

        # ── Execute the step ─────────────────────────────────────────────────
        $result = New-StepResult -StepNumber $stepDef.Number -Name $stepDef.Name -Critical $stepDef.Critical

        # "In progress" hint — lets the admin see which step is running while
        # waiting for potentially slow Graph/Exchange calls.
        [Spectre.Console.AnsiConsole]::MarkupLine(
            "  [grey]▶ [[$($stepDef.Number)/$totalSteps]] $([Spectre.Console.Markup]::Escape($stepDef.Name)) ...[/]"
        )

        $result.startedAt = [datetime]::UtcNow

        try {
            # Step functions are responsible for their own dry-run guards:
            #   if (-not $Ctx.dryRun) { <write operation> }
            & $stepDef.Fn $Ctx $result

            if ($result.status -eq 'pending') {
                # Step function completed without setting status — default success.
                $result.status = 'success'
            }
        } catch {
            # Override to failure only if the step function did not already set
            # 'partial' (some per-item ops succeeded before the throw).
            if ($result.status -ne 'partial') {
                $result.status = 'failure'
            }
            $result.error = [PSCustomObject]@{
                message    = $_.Exception.Message
                type       = $_.Exception.GetType().FullName
                stackTrace = $_.ScriptStackTrace
            }
            if ($stepDef.Critical) {
                $Ctx.haltFlow = $true
            }
        } finally {
            $result.completedAt = [datetime]::UtcNow
            if ($result.startedAt) {
                $result.durationMs = ($result.completedAt - $result.startedAt).TotalMilliseconds
            }
            $Ctx.auditLog.steps.Add($result)
            Show-StepLine -Result $result -TotalSteps $totalSteps
        }
    }
}

function Show-FinalSummary {
    <#
    .SYNOPSIS
        Renders a Spectre Table of per-step outcomes followed by a footer Panel
        with totals, duration, log path, and webhook delivery status.
        Called once after Invoke-Flow, Update-AuditSummary, and both Write-AuditLog
        calls complete.
    #>
    param([Parameter(Mandatory)] [PSCustomObject] $Ctx)

    $summary = $Ctx.auditLog.summary
    $steps   = $Ctx.auditLog.steps

    [Spectre.Console.AnsiConsole]::WriteLine('')
    Show-SpectreRule -Title 'Offboarding Complete' -Color ([Spectre.Console.Color]::Cyan1)
    [Spectre.Console.AnsiConsole]::WriteLine('')

    # ── Per-step results ───────────────────────────────────────────────────────
    # Rendered as MarkupLine rows rather than a Spectre Table because both
    # Table.AddRow overloads (string[] and IRenderable[]) are extension methods
    # that PowerShell 7 cannot resolve via normal method dispatch.

    Show-SpectreRule -Color ([Spectre.Console.Color]::Grey)
    foreach ($step in $steps) {
        $statusMarkup = switch ($step.status) {
            'success' { '[green]✓ Success[/]'  }
            'failure' { '[red]✗ Failed[/]'     }
            'partial' { '[yellow]⚠ Partial[/]' }
            'skipped' { '[grey]↷ Skipped[/]'   }
            default   { "[white]$($step.status)[/]" }
        }

        $durStr = if ($null -ne $step.durationMs) {
            "[grey]($([math]::Round($step.durationMs / 1000, 1))s)[/]"
        } else { '' }

        $notes = ''
        if ($step.status -eq 'failure' -and $step.error -and $step.error.message) {
            $raw   = ($step.error.message -replace "`n.*", '')
            $raw   = if ($raw.Length -gt 60) { $raw.Substring(0, 57) + '...' } else { $raw }
            $notes = "  [grey]— $([Spectre.Console.Markup]::Escape($raw))[/]"
        } elseif ($step.status -eq 'partial' -and $step.details.items) {
            $nFail = @($step.details.items | Where-Object { $_.status -eq 'failed' }).Count
            $notes = "  [grey]— $nFail/$($step.details.items.Count) items failed[/]"
        }

        $n    = [Spectre.Console.Markup]::Escape([string]$step.stepNumber)
        $name = [Spectre.Console.Markup]::Escape($step.name)
        [Spectre.Console.AnsiConsole]::MarkupLine(
            "  [grey][[$n]][/] $name  $statusMarkup  $durStr$notes"
        )
    }
    Show-SpectreRule -Color ([Spectre.Console.Color]::Grey)
    [Spectre.Console.AnsiConsole]::WriteLine('')

    # ── Footer summary panel ───────────────────────────────────────────────────

    $totalMs     = if ($null -ne $Ctx.auditLog.durationMs) { $Ctx.auditLog.durationMs } else { 0 }
    $totalDurStr = if ($totalMs -ge 60000) {
        "$([math]::Floor($totalMs / 60000))m $([math]::Round(($totalMs % 60000) / 1000))s"
    } else {
        "$([math]::Round($totalMs / 1000, 1))s"
    }

    $overallStatus = if ($summary) { $summary.overallStatus } else { 'unknown' }
    $overallColor  = switch ($overallStatus) {
        'success'               { 'green'  }
        'completed_with_errors' { 'yellow' }
        'halted'                { 'red'    }
        default                 { 'white'  }
    }

    $succStr = if ($summary) { [string]$summary.succeeded } else { '0' }
    $failStr = if ($summary) { [string]$summary.failed    } else { '0' }
    $partStr = if ($summary) { [string]$summary.partial   } else { '0' }
    $skipStr = if ($summary) { [string]$summary.skipped   } else { '0' }

    $dryRunLine = if ($Ctx.dryRun) {
        '[yellow]YES — no changes were made[/]'
    } else {
        '[green]NO — live run[/]'
    }

    $logDirValue = if ($Ctx.logDir) { $Ctx.logDir } else { '(unavailable)' }
    $safeLogDir  = [Spectre.Console.Markup]::Escape($logDirValue)

    $webhookLine = if ($Ctx.auditLog.webhook.configured) {
        if ($Ctx.auditLog.webhook.delivered) {
            "[green]Delivered (HTTP $($Ctx.auditLog.webhook.responseCode))[/]"
        } else {
            $code = if ($null -ne $Ctx.auditLog.webhook.responseCode) {
                [string]$Ctx.auditLog.webhook.responseCode
            } else { 'N/A' }
            "[yellow]Failed — HTTP $code[/]"
        }
    } else {
        '[grey]Not configured (ITOPS_WEBHOOK_URL unset)[/]'
    }

    $footerLines = [System.Collections.Generic.List[string]]::new()
    $footerLines.Add("[$overallColor bold]$($overallStatus.ToUpper())[/]")
    $footerLines.Add('')
    $footerLines.Add("[white]Duration:[/]  $totalDurStr")
    $footerLines.Add(
        "[white]Results:[/]   [green]$succStr succeeded[/]  " +
        "[red]$failStr failed[/]  " +
        "[yellow]$partStr partial[/]  " +
        "[grey]$skipStr skipped[/]"
    )
    $footerLines.Add('')
    $footerLines.Add("[white]Dry run:[/]   $dryRunLine")
    $footerLines.Add("[white]Log path:[/]  [blue]$safeLogDir[/]")
    $footerLines.Add("[white]Webhook:[/]   $webhookLine")

    if ($summary -and ($summary.failed -gt 0 -or $summary.partial -gt 0)) {
        $footerLines.Add('')
        $footerLines.Add(
            '[yellow]⚠  Manual cleanup may be needed for failed steps. See audit.json for details.[/]'
        )
    }

    $footerPanel             = [Spectre.Console.Panel]::new(($footerLines -join "`n"))
    $footerPanel.Header      = [Spectre.Console.PanelHeader]::new(' Summary ')
    $footerPanel.Border      = [Spectre.Console.BoxBorder]::Rounded
    $footerPanel.BorderStyle = [Spectre.Console.Style]::new([Spectre.Console.Color]::Cyan1)
    $footerPanel.Padding     = [Spectre.Console.Padding]::new(2, 1, 2, 1)

    [Spectre.Console.AnsiConsole]::Write($footerPanel)
    [Spectre.Console.AnsiConsole]::WriteLine('')
}

function Show-FlowConfirmation {
    <#
    .SYNOPSIS
        Renders a Spectre Panel summarising what is about to happen, then requires
        the admin to type a randomly generated 4-character code (case-sensitive,
        exact match) to proceed. Returns $true on confirmation, $false on cancel.

        $FlowDef is an array of [PSCustomObject]@{ Number; Name; Critical } —
        the same objects used by Invoke-Flow. Defined in SECTION 10 (chunk h).
        If $FlowDef is empty or null, the step list is omitted from the panel.
    #>
    param(
        [Parameter(Mandatory)] [PSCustomObject] $Ctx,
        [Parameter(Mandatory)] [object[]]       $FlowDef
    )

    $flowLabel = if ($Ctx.flow -eq 'v1') {
        'Flow v1 — Full Offboarding (12 steps)'
    } else {
        'Flow Lite — Disable + Hide (6 steps)'
    }

    # Random 4-char code: uppercase letters + digits.
    $chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789'
    $code  = -join (1..4 | ForEach-Object { $chars[(Get-Random -Maximum $chars.Length)] })

    # Escape every user-supplied value before embedding in Spectre markup.
    $safeTarget = [Spectre.Console.Markup]::Escape($Ctx.target.displayName)
    $safeUpn    = [Spectre.Console.Markup]::Escape($Ctx.target.upn)
    $safeDept   = [Spectre.Console.Markup]::Escape(($Ctx.target.department ?? '(none)'))
    $safeMgr    = if ($Ctx.target.manager) {
        [Spectre.Console.Markup]::Escape($Ctx.target.manager.displayName)
    } else { '(none)' }

    $dryRunLine = if ($Ctx.dryRun) {
        '[yellow]YES — read-only, no changes will be made[/]'
    } else {
        '[red bold]NO — live run, changes will be applied[/]'
    }

    $delegatePart = if ($Ctx.delegateTarget) {
        "`n[white]Delegate:[/]   [cyan]$([Spectre.Console.Markup]::Escape($Ctx.delegateTarget.displayName))[/]" +
        " ($([Spectre.Console.Markup]::Escape($Ctx.delegateTarget.upn)))"
    } else { '' }

    $stepLines = ($FlowDef | ForEach-Object {
        $critMark = if ($_.Critical) {
            '[red](halt on fail)[/]'
        } else {
            '[grey](continue on fail)[/]'
        }
        "  [[$($_.Number)]] $([Spectre.Console.Markup]::Escape($_.Name))  $critMark"
    }) -join "`n"

    $safeCode = [Spectre.Console.Markup]::Escape($code)

    $content = (
        "[white]User:[/]       [green bold]$safeTarget[/]`n" +
        "[white]UPN:[/]        [blue]$safeUpn[/]`n" +
        "[white]Department:[/] $safeDept`n" +
        "[white]Manager:[/]    $safeMgr$delegatePart`n`n" +
        "[white]Flow:[/]       $([Spectre.Console.Markup]::Escape($flowLabel))`n" +
        "[white]Dry run:[/]    $dryRunLine`n`n" +
        "[white]Steps to execute:[/]`n" +
        $stepLines + "`n`n" +
        "[white bold]Confirmation code:[/]  [cyan bold]$safeCode[/]"
    )

    $panel = [Spectre.Console.Panel]::new($content)
    $panel.Header      = [Spectre.Console.PanelHeader]::new(' Confirm Offboarding ')
    $panel.Border      = [Spectre.Console.BoxBorder]::Rounded
    $panel.BorderStyle = [Spectre.Console.Style]::new([Spectre.Console.Color]::Yellow)
    $panel.Padding     = [Spectre.Console.Padding]::new(2, 1, 2, 1)

    [Spectre.Console.AnsiConsole]::WriteLine('')
    [Spectre.Console.AnsiConsole]::Write($panel)
    [Spectre.Console.AnsiConsole]::WriteLine('')

    $typedCode = Read-Host 'Type the code above exactly to proceed (anything else cancels)'

    # Spec section 13: case-sensitive exact match — PowerShell -eq is case-insensitive,
    # so [string]::Equals with Ordinal comparison is required here.
    if (-not [string]::Equals($typedCode, $code, [StringComparison]::Ordinal)) {
        [Spectre.Console.AnsiConsole]::WriteLine('')
        [Spectre.Console.AnsiConsole]::MarkupLine('[yellow]Code did not match — cancelled. Returning to menu.[/]')
        [Spectre.Console.AnsiConsole]::WriteLine('')
        return $false
    }

    return $true
}

function Show-DryRunPrompt {
    <#
    .SYNOPSIS
        Asks whether to run in dry-run mode. Returns $true (dry run) or $false (live).
        Default is live (N) — admin must explicitly opt into dry-run.
    #>
    [Spectre.Console.AnsiConsole]::WriteLine('')
    [Spectre.Console.AnsiConsole]::MarkupLine('[cyan]Run as dry-run?[/] [grey](no changes will be made)[/]')

    $prompt = [Spectre.Console.SelectionPrompt[string]]::new()
    $prompt.Title = '[cyan]Choose mode:[/]'
    [void]$prompt.AddChoice('Live run  (changes will be made)')
    [void]$prompt.AddChoice('Dry run   (read-only — nothing changes)')

    $choice = [Spectre.Console.AnsiConsole]::Prompt($prompt)
    return $choice -like 'Dry run*'
}

function Show-MainMenu {
    <#
    .SYNOPSIS
        Displays the main menu in a loop. Each iteration: pick a flow, pick
        user(s), set dry-run, confirm with a 4-char code, run the flow, show
        summary. Loops back to the menu after each run.
    #>
    param([Parameter(Mandatory)] [PSCustomObject] $Ctx)

    $choiceV1   = 'Offboard user (Flow v1   — full 12-step offboarding)'
    $choiceLite = 'Offboard user (Flow Lite — disable + hide only)'
    $choiceExit = 'Exit'

    while ($true) {
        Show-SpectreRule -Title 'Main Menu' -Color ([Spectre.Console.Color]::Cyan1)
        [Spectre.Console.AnsiConsole]::WriteLine('')

        $prompt = [Spectre.Console.SelectionPrompt[string]]::new()
        $prompt.Title = '[cyan]What would you like to do?[/]'
        [void]$prompt.AddChoice($choiceV1)
        [void]$prompt.AddChoice($choiceLite)
        [void]$prompt.AddChoice($choiceExit)

        $selection = [Spectre.Console.AnsiConsole]::Prompt($prompt)

        switch ($selection) {
            $choiceV1 {
                $Ctx.flow          = 'v1'
                $Ctx.target        = $null
                $Ctx.delegateTarget = $null

                # ── Pick target user (the person being offboarded) ────────────
                $target = Select-User -Title 'Flow v1 — Select the user to offboard'
                if (-not $target) {
                    [Spectre.Console.AnsiConsole]::MarkupLine('[yellow]No user selected — returning to menu.[/]')
                    break
                }
                $Ctx.target = $target

                # ── Pick delegate target (inherits mailbox + OneDrive) ─────────
                $safeTargetName = [Spectre.Console.Markup]::Escape($target.displayName)
                $delegate = Select-User `
                    -Title "Flow v1 — Select who receives $($target.displayName)'s mailbox and OneDrive access" `
                    -ExcludeUpns @($target.upn)
                if (-not $delegate) {
                    [Spectre.Console.AnsiConsole]::MarkupLine('[yellow]No delegate selected — returning to menu.[/]')
                    break
                }
                $Ctx.delegateTarget = $delegate

                $Ctx.dryRun = Show-DryRunPrompt

                $confirmed = Show-FlowConfirmation -Ctx $Ctx -FlowDef $script:FLOW_V1
                if (-not $confirmed) { break }

                New-LogFolder -Ctx $Ctx
                New-AuditLog  -Ctx $Ctx
                Start-RunTranscript -LogDir $Ctx.logDir

                $Ctx.haltFlow = $false  # reset in case of prior run in same session

                try {
                    Invoke-Flow -Ctx $Ctx -FlowDef $script:FLOW_V1
                    Update-AuditSummary -Ctx $Ctx
                    Write-AuditLog -Ctx $Ctx         # flush before webhook
                    Send-Webhook   -Ctx $Ctx
                    Write-AuditLog -Ctx $Ctx         # re-flush to capture webhook result
                    Show-FinalSummary -Ctx $Ctx
                } catch {
                    [Spectre.Console.AnsiConsole]::MarkupLine(
                        "[red]Unexpected error: $([Spectre.Console.Markup]::Escape($_.Exception.Message))[/]"
                    )
                    try { Update-AuditSummary -Ctx $Ctx } catch {}
                    try { Write-AuditLog -Ctx $Ctx } catch {}
                } finally {
                    Stop-RunTranscript
                }

                $Ctx.haltFlow      = $false
                $Ctx.target        = $null
                $Ctx.delegateTarget = $null
                break
            }
            $choiceLite {
                $Ctx.flow          = 'lite'
                $Ctx.target        = $null
                $Ctx.delegateTarget = $null   # Flow Lite has no delegate

                # ── Pick target user ───────────────────────────────────────────
                $target = Select-User -Title 'Flow Lite — Select the user to offboard'
                if (-not $target) {
                    [Spectre.Console.AnsiConsole]::MarkupLine('[yellow]No user selected — returning to menu.[/]')
                    break
                }
                $Ctx.target = $target

                $Ctx.dryRun = Show-DryRunPrompt

                $confirmed = Show-FlowConfirmation -Ctx $Ctx -FlowDef $script:FLOW_LITE
                if (-not $confirmed) { break }

                New-LogFolder -Ctx $Ctx
                New-AuditLog  -Ctx $Ctx
                Start-RunTranscript -LogDir $Ctx.logDir

                $Ctx.haltFlow = $false  # reset in case of prior run in same session

                try {
                    Invoke-Flow -Ctx $Ctx -FlowDef $script:FLOW_LITE
                    Update-AuditSummary -Ctx $Ctx
                    Write-AuditLog -Ctx $Ctx         # flush before webhook (webhook.delivered = false)
                    Send-Webhook   -Ctx $Ctx
                    Write-AuditLog -Ctx $Ctx         # re-flush to capture webhook delivery result
                    Show-FinalSummary -Ctx $Ctx
                } catch {
                    [Spectre.Console.AnsiConsole]::MarkupLine(
                        "[red]Unexpected error: $([Spectre.Console.Markup]::Escape($_.Exception.Message))[/]"
                    )
                    try { Update-AuditSummary -Ctx $Ctx } catch {}
                    try { Write-AuditLog -Ctx $Ctx } catch {}
                } finally {
                    Stop-RunTranscript
                }

                # Reset flow-level state before returning to the menu loop.
                $Ctx.haltFlow      = $false
                $Ctx.target        = $null
                $Ctx.delegateTarget = $null
                break
            }
            $choiceExit {
                [Spectre.Console.AnsiConsole]::WriteLine('')
                [Spectre.Console.AnsiConsole]::MarkupLine('[green]Goodbye.[/]')
                [Spectre.Console.AnsiConsole]::WriteLine('')
                exit 0
            }
        }
    }
}

# ══════════════════════════════════════════════════════════════════════════════
# SECTION 11.5 — CSV batch mode (sequential Flow v1)
# ══════════════════════════════════════════════════════════════════════════════

function Get-CsvField {
    <#
    .SYNOPSIS
        Reads the first non-empty value among $Names from an Import-Csv row.
        Property lookup is case-insensitive. Returns $null when none are set.
        Guards against Set-StrictMode throwing on absent properties by using
        PSObject.Properties rather than direct member access.
    #>
    param([Parameter(Mandatory)] $Row, [Parameter(Mandatory)] [string[]] $Names)

    foreach ($n in $Names) {
        $prop = $Row.PSObject.Properties[$n]
        if ($prop -and -not [string]::IsNullOrWhiteSpace([string]$prop.Value)) {
            return ([string]$prop.Value).Trim()
        }
    }
    return $null
}

function Get-BatchUpnFromCsv {
    <#
    .SYNOPSIS
        Parses the input file into an ordered, de-duplicated list of UPNs/emails.

        Detects a header line containing Email / UserPrincipalName / UPN / Mail and
        parses with Import-Csv; otherwise treats each line as a single email
        (first comma-field if multiple). Blank lines and #-comments are ignored.
        Throws if the file is missing or yields zero usable entries.
    #>
    param([Parameter(Mandatory)] [string] $Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        throw "CSV file not found: $Path"
    }

    $raw = @(Get-Content -LiteralPath $Path -ErrorAction Stop)
    if ($raw.Count -eq 0) {
        throw "Input file is empty: $Path"
    }

    $result = [System.Collections.Generic.List[string]]::new()
    $seen   = [System.Collections.Generic.HashSet[string]]::new(
        [System.StringComparer]::OrdinalIgnoreCase)

    $hasHeader = $raw[0] -match '(?i)\b(email|userprincipalname|upn|mail)\b'

    if ($hasHeader) {
        foreach ($row in (Import-Csv -LiteralPath $Path)) {
            $email = Get-CsvField -Row $row -Names @('Email', 'UserPrincipalName', 'UPN', 'Mail')
            if ($email -and $seen.Add($email)) { $result.Add($email) }
        }
    } else {
        foreach ($line in $raw) {
            $trimmed = $line.Trim()
            if ($trimmed -eq '' -or $trimmed.StartsWith('#')) { continue }
            $email = (($trimmed -split ',')[0]).Trim().Trim('"')
            if ($email -and $seen.Add($email)) { $result.Add($email) }
        }
    }

    if ($result.Count -eq 0) {
        throw "No usable email addresses found in: $Path"
    }

    # Comma prevents PowerShell unrolling a single-entry list to a bare string,
    # which would make $upns.Count throw under Set-StrictMode -Version Latest.
    return ,$result
}

function Resolve-UserByUpn {
    <#
    .SYNOPSIS
        Resolves a UPN/email to a target object matching Select-User's shape
        (id, upn, displayName, department, jobTitle, mail, manager). Tries
        userPrincipalName first, then mail. Returns $null if not found.
    #>
    param([Parameter(Mandatory)] [string] $Upn)

    # Escape single quotes for the OData filter to avoid breaking the query.
    $safe   = $Upn -replace "'", "''"
    $fields = 'Id,DisplayName,UserPrincipalName,Mail,JobTitle,Department'

    $user = $null
    try {
        $user = Get-MgUser -Filter "userPrincipalName eq '$safe'" -Property $fields -ErrorAction Stop |
            Select-Object -First 1
    } catch { }

    if (-not $user) {
        try {
            $user = Get-MgUser -Filter "mail eq '$safe'" -Property $fields -ErrorAction Stop |
                Select-Object -First 1
        } catch { }
    }

    if (-not $user) { return $null }

    # Manager (best-effort — same logic as Select-User).
    $manager = $null
    try {
        $mgrObj  = Get-MgUserManager -UserId $user.Id -ErrorAction Stop
        $manager = [PSCustomObject]@{
            id          = $mgrObj.Id
            upn         = (Resolve-GraphProp $mgrObj.AdditionalProperties 'userPrincipalName' '')
            displayName = (Resolve-GraphProp $mgrObj.AdditionalProperties 'displayName'       '')
        }
    } catch { }

    return [PSCustomObject]@{
        id          = $user.Id
        upn         = $user.UserPrincipalName
        displayName = $user.DisplayName
        department  = $user.Department
        jobTitle    = $user.JobTitle
        mail        = $user.Mail
        manager     = $manager
    }
}

function Resolve-BatchDelegate {
    <#
    .SYNOPSIS
        Picks the Flow v1 delegate for a batch target: the user's manager when
        present, otherwise the configured fallback ($BATCH_DELEGATE_FALLBACK).
        Returns a delegateTarget object (id, upn, displayName) plus a 'source'
        tag for the confirmation display. The fallback is resolved through Graph
        so its id/displayName are populated when the mailbox exists; if it cannot
        be resolved the email is still used so the step runs and logs any failure.
    #>
    param([Parameter(Mandatory)] [PSCustomObject] $Target)

    if ($Target.manager -and -not [string]::IsNullOrWhiteSpace($Target.manager.upn)) {
        return [PSCustomObject]@{
            id          = $Target.manager.id
            upn         = $Target.manager.upn
            displayName = $Target.manager.displayName
            source      = 'manager'
        }
    }

    $fallback = Resolve-UserByUpn $script:BATCH_DELEGATE_FALLBACK
    if ($fallback) {
        return [PSCustomObject]@{
            id          = $fallback.id
            upn         = $fallback.upn
            displayName = $fallback.displayName
            source      = 'fallback'
        }
    }

    return [PSCustomObject]@{
        id          = $null
        upn         = $script:BATCH_DELEGATE_FALLBACK
        displayName = $script:BATCH_DELEGATE_FALLBACK
        source      = 'fallback (unresolved in directory)'
    }
}

function Show-BatchConfirmation {
    <#
    .SYNOPSIS
        Shows the full batch (resolved users + their delegates), any unresolved
        rows, the flow, and the dry-run mode, then requires a single 4-char code
        to proceed. Returns $true on confirm, $false on cancel. One gate for the
        whole batch — there is no per-user confirmation in batch mode.
    #>
    param(
        [Parameter(Mandatory)] [object[]] $Entries,
        [Parameter()]          [string[]] $Unresolved = @(),
        [Parameter(Mandatory)] [bool]     $DryRun
    )

    $chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789'
    $code  = -join (1..4 | ForEach-Object { $chars[(Get-Random -Maximum $chars.Length)] })

    $dryRunLine = if ($DryRun) {
        '[yellow]YES — read-only, no changes will be made[/]'
    } else {
        '[red bold]NO — live run, changes will be applied[/]'
    }

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("[white]Flow:[/]     Flow v1 — Full Offboarding (12 steps), run sequentially")
    $lines.Add("[white]Dry run:[/]  $dryRunLine")
    $lines.Add("[white]Users:[/]    $($Entries.Count)")
    $lines.Add('')

    $i = 0
    foreach ($e in $Entries) {
        $i++
        $u  = [Spectre.Console.Markup]::Escape($e.target.displayName)
        $uu = [Spectre.Console.Markup]::Escape($e.target.upn)
        $d  = [Spectre.Console.Markup]::Escape($e.delegate.displayName)
        $ds = [Spectre.Console.Markup]::Escape($e.delegate.source)
        $lines.Add("  [grey][[$i]][/] [green]$u[/] [grey]($uu)[/]")
        $lines.Add("       [grey]-> delegate:[/] [cyan]$d[/] [grey]($ds)[/]")
    }

    if ($Unresolved.Count -gt 0) {
        $lines.Add('')
        $lines.Add("[yellow]Not found in directory (will be SKIPPED):[/]")
        foreach ($x in $Unresolved) {
            $lines.Add("  [yellow]• $([Spectre.Console.Markup]::Escape($x))[/]")
        }
    }

    $lines.Add('')
    $lines.Add("[white bold]Confirmation code:[/]  [cyan bold]$([Spectre.Console.Markup]::Escape($code))[/]")

    $panel = [Spectre.Console.Panel]::new(($lines -join "`n"))
    $panel.Header      = [Spectre.Console.PanelHeader]::new(' Confirm Batch Offboarding ')
    $panel.Border      = [Spectre.Console.BoxBorder]::Rounded
    $panel.BorderStyle = [Spectre.Console.Style]::new([Spectre.Console.Color]::Yellow)
    $panel.Padding     = [Spectre.Console.Padding]::new(2, 1, 2, 1)

    [Spectre.Console.AnsiConsole]::WriteLine('')
    [Spectre.Console.AnsiConsole]::Write($panel)
    [Spectre.Console.AnsiConsole]::WriteLine('')

    $typed = Read-Host 'Type the code above exactly to run the batch (anything else cancels)'
    if (-not [string]::Equals($typed, $code, [StringComparison]::Ordinal)) {
        [Spectre.Console.AnsiConsole]::MarkupLine('[yellow]Code did not match — batch cancelled.[/]')
        return $false
    }
    return $true
}

function Invoke-BatchOffboard {
    <#
    .SYNOPSIS
        Batch entry point. Parses the CSV, resolves every user and delegate,
        confirms once, then runs Flow v1 sequentially per user — each with its
        own log folder, audit.json, transcript, and webhook POST. Prints a
        roll-up of per-user outcomes at the end.
    #>
    param(
        [Parameter(Mandatory)] [PSCustomObject] $Ctx,
        [Parameter(Mandatory)] [string]         $CsvPath,
        [Parameter()]          [bool]           $DryRunSwitch = $false,
        [Parameter()]          [bool]           $DryRunSpecified = $false
    )

    Show-SpectreRule -Title 'Batch Offboarding (CSV)' -Color ([Spectre.Console.Color]::Cyan1)
    [Spectre.Console.AnsiConsole]::WriteLine('')

    $upns = Get-BatchUpnFromCsv -Path $CsvPath
    [Spectre.Console.AnsiConsole]::MarkupLine(
        "[grey]Read $($upns.Count) address(es) from $([Spectre.Console.Markup]::Escape($CsvPath)). Resolving against the directory ...[/]"
    )

    $entries    = [System.Collections.Generic.List[object]]::new()
    $unresolved = [System.Collections.Generic.List[string]]::new()

    foreach ($upn in $upns) {
        $target = Resolve-UserByUpn $upn
        if (-not $target) {
            $unresolved.Add($upn)
            continue
        }
        $delegate = Resolve-BatchDelegate -Target $target
        $entries.Add([PSCustomObject]@{ target = $target; delegate = $delegate })
    }

    if ($entries.Count -eq 0) {
        [Spectre.Console.AnsiConsole]::MarkupLine('[red]None of the supplied addresses resolved to a directory user. Nothing to do.[/]')
        return
    }

    # Dry-run: honour -DryRun if it was passed on the command line, else ask once.
    $dryRun = if ($DryRunSpecified) { $DryRunSwitch } else { Show-DryRunPrompt }

    if (-not (Show-BatchConfirmation -Entries $entries.ToArray() -Unresolved $unresolved.ToArray() -DryRun $dryRun)) {
        return
    }

    $rollup = [System.Collections.Generic.List[object]]::new()

    foreach ($entry in $entries) {
        $Ctx.flow           = 'v1'
        $Ctx.target         = $entry.target
        $Ctx.delegateTarget = $entry.delegate
        $Ctx.dryRun         = $dryRun
        $Ctx.haltFlow       = $false

        [Spectre.Console.AnsiConsole]::WriteLine('')
        Show-SpectreRule -Title "Offboarding $($entry.target.displayName)" -Color ([Spectre.Console.Color]::Cyan1)

        $status = 'unknown'
        try {
            New-LogFolder      -Ctx $Ctx
            New-AuditLog       -Ctx $Ctx
            Start-RunTranscript -LogDir $Ctx.logDir

            try {
                Invoke-Flow         -Ctx $Ctx -FlowDef $script:FLOW_V1
                Update-AuditSummary -Ctx $Ctx
                Write-AuditLog      -Ctx $Ctx
                Send-Webhook        -Ctx $Ctx
                Write-AuditLog      -Ctx $Ctx
                Show-FinalSummary   -Ctx $Ctx
                $status = if ($Ctx.auditLog.summary) { $Ctx.auditLog.summary.overallStatus } else { 'unknown' }
            } catch {
                [Spectre.Console.AnsiConsole]::MarkupLine(
                    "[red]Unexpected error: $([Spectre.Console.Markup]::Escape($_.Exception.Message))[/]"
                )
                try { Update-AuditSummary -Ctx $Ctx } catch { }
                try { Write-AuditLog -Ctx $Ctx } catch { }
                $status = 'error'
            } finally {
                Stop-RunTranscript
            }
        } catch {
            # Failure setting up logging for this user — record and continue.
            [Spectre.Console.AnsiConsole]::MarkupLine(
                "[red]Could not start run for $([Spectre.Console.Markup]::Escape($entry.target.upn)): $([Spectre.Console.Markup]::Escape($_.Exception.Message))[/]"
            )
            $status = 'error'
        }

        $rollup.Add([PSCustomObject]@{
            upn    = $entry.target.upn
            name   = $entry.target.displayName
            status = $status
            logDir = $Ctx.logDir
        })

        # Reset per-user state before the next iteration.
        $Ctx.haltFlow       = $false
        $Ctx.target         = $null
        $Ctx.delegateTarget = $null
        $Ctx.logDir         = ''
        $Ctx.auditLog       = $null
    }

    # ── Batch roll-up ──────────────────────────────────────────────────────────
    [Spectre.Console.AnsiConsole]::WriteLine('')
    Show-SpectreRule -Title 'Batch Complete' -Color ([Spectre.Console.Color]::Cyan1)
    foreach ($r in $rollup) {
        $color = switch ($r.status) {
            'success'               { 'green'  }
            'completed_with_errors' { 'yellow' }
            'halted'                { 'red'    }
            'error'                 { 'red'    }
            default                 { 'white'  }
        }
        $n = [Spectre.Console.Markup]::Escape($r.name)
        $u = [Spectre.Console.Markup]::Escape($r.upn)
        [Spectre.Console.AnsiConsole]::MarkupLine(
            "  [$color]$($r.status.ToUpper())[/]  [white]$n[/] [grey]($u)[/]"
        )
    }
    if ($unresolved.Count -gt 0) {
        [Spectre.Console.AnsiConsole]::MarkupLine("  [yellow]SKIPPED (not found): $($unresolved.Count)[/]")
    }
    [Spectre.Console.AnsiConsole]::WriteLine('')
}

# ══════════════════════════════════════════════════════════════════════════════
# SECTION 12 — Entry point
# ══════════════════════════════════════════════════════════════════════════════

function Main {
    param(
        [Parameter()] [string] $CsvPath         = '',
        [Parameter()] [bool]   $DryRunSwitch    = $false,
        [Parameter()] [bool]   $DryRunSpecified = $false
    )

    # ── Bootstrap ─────────────────────────────────────────────────────────────
    # Install-Prerequisites exits cleanly if anything was installed (restart
    # required). Returns normally only when all modules are present and correct.
    Install-Prerequisites

    # Import Exchange with pinned version AFTER confirming it is installed.
    # Without -RequiredVersion, Import-Module picks the highest available
    # version, which may be 3.7.x — silently defeating the 3.6.0 pin.
    Import-Module ExchangeOnlineManagement -RequiredVersion 3.6.0 -ErrorAction Stop

    # Pre-load all Graph modules. Some (e.g. Microsoft.Graph.Users.Actions,
    # Microsoft.Graph.Identity.DirectoryManagement) do not auto-load reliably
    # under $ErrorActionPreference = 'Stop', causing CommandNotFoundException
    # before -ErrorAction on the individual cmdlet can suppress the error.
    foreach ($graphMod in @(
        'Microsoft.Graph.Authentication',
        'Microsoft.Graph.Users',
        'Microsoft.Graph.Users.Actions',
        'Microsoft.Graph.Groups',
        'Microsoft.Graph.Identity.SignIns',
        'Microsoft.Graph.Identity.DirectoryManagement',
        'Microsoft.Graph.Files'
    )) {
        Import-Module $graphMod -ErrorAction SilentlyContinue
    }

    # ── Run ───────────────────────────────────────────────────────────────────
    $ctx = New-RunContext

    try {
        # Load Spectre.Console before any output — all subsequent display goes
        # through [Spectre.Console.AnsiConsole] rather than Write-Host.
        Initialize-Spectre
        Show-TitleBanner

        # Auth sequence per spec section 3:
        #   Graph login → tenant confirmation → Exchange login → tool ready.
        Connect-GraphSession $ctx
        Confirm-Tenant   $ctx    # exits cleanly (via exit 0) if admin answers N
        Connect-Exchange $ctx

        if ($CsvPath) {
            # Non-interactive batch: Flow v1 sequentially over the CSV.
            Invoke-BatchOffboard -Ctx $ctx `
                                 -CsvPath $CsvPath `
                                 -DryRunSwitch $DryRunSwitch `
                                 -DryRunSpecified $DryRunSpecified
        } else {
            # Interactive main menu loop — runs until the admin chooses Exit.
            Show-MainMenu $ctx
        }
    } finally {
        # Disconnect-All runs on every exit path: normal return, exit, or throw.
        Disconnect-All
    }
}

Main -CsvPath $CsvPath `
     -DryRunSwitch:([bool]$DryRun) `
     -DryRunSpecified:($PSBoundParameters.ContainsKey('DryRun'))
