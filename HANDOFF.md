# IT Operations Console — v1 Build Brief

A handoff document for Claude Code to implement v1 of an internal IT admin tool for Microsoft 365 user offboarding.

---

## 1. Goal & Scope

Build a single-file PowerShell 7 script (`offboard.ps1`) that runs on macOS and Windows, presenting a TUI for IT admins to perform user offboarding operations against a Microsoft 365 tenant.

**In scope for v1:**
- Two offboarding flows: full ("Flow v1") and lightweight ("Flow Lite")
- Browser-based interactive Microsoft login (Global Admin)
- Local audit log + webhook POST per run
- Dry-run mode
- Auto-installation of pinned module versions on first run

**Out of scope for v1 (do not build):**
- Anything other than the two offboarding flows
- App registration / custom ClientId (using Microsoft default)
- Auto-update of the script
- GitHub-distributed module loader
- Code signing
- CLI argument support
- Two-person approval flow
- Mobile device wipe, OOO message, mail forwarding, password reset
- Concurrency locking across multiple admins

---

## 2. Tech Stack (Pinned)

| Component | Version | Purpose |
|---|---|---|
| PowerShell | 7.0+ (enforce at script start) | Runtime |
| ExchangeOnlineManagement | **3.6.0** (pinned, do not upgrade) | Mailbox operations |
| Microsoft.Graph.Authentication | latest | Graph auth |
| Microsoft.Graph.Users | latest | User operations |
| Microsoft.Graph.Groups | latest | Group operations |
| Microsoft.Graph.Identity.SignIns | latest | Session revoke, MFA methods |
| Microsoft.Graph.Identity.DirectoryManagement | latest | Admin role ops, license ops |
| Microsoft.Graph.Files | latest | OneDrive operations |
| Microsoft.PowerShell.ConsoleGuiTools | latest | `Out-ConsoleGridView` for user picker |
| Spectre.Console (.NET DLL via `PwshSpectreConsole` module) | latest | TUI rendering |

**Critical version note:** ExchangeOnlineManagement 3.7.x has a known regression on macOS 26+ that breaks browser-based auth (`PlatformNotSupportedException`). Pin to 3.6.0. Do not auto-upgrade. If a future version is verified to work, update this pin explicitly.

**ClientId:** Microsoft's default `14d82eec-204b-4c2f-b7e8-296a70dab67e` ("Microsoft Graph Command Line Tools"). Do not specify `-ClientId` on `Connect-MgGraph`; let it default.

**TenantId:** Do not hardcode. Extract from `(Get-MgContext).TenantId` after sign-in. Display for confirmation before any destructive action.

---

## 3. Authentication Flow

**Browser-based only. No device code, no `-UseDeviceCode`, no `-Device` flags anywhere.**

Sequence:
1. `Connect-MgGraph -Scopes <scope list>` → opens system browser → admin signs in → token returned
2. `Get-MgContext` → extract `TenantId`, `Account` (admin UPN)
3. Display: signed-in admin UPN + tenant ID + tenant display name. Require explicit confirmation to proceed.
4. `Connect-ExchangeOnline -ShowBanner:$false` → opens browser again (separate auth context for Exchange) → admin signs in
5. Tool ready

**Required Graph scopes (request all on Connect-MgGraph):**
```
User.ReadWrite.All
Group.ReadWrite.All
GroupMember.ReadWrite.All
Directory.ReadWrite.All
RoleManagement.ReadWrite.Directory
UserAuthenticationMethod.ReadWrite.All
Files.ReadWrite.All
Sites.ReadWrite.All
Organization.Read.All
```

**Disconnect at end of every run** (success or failure): `Disconnect-MgGraph`, `Disconnect-ExchangeOnline -Confirm:$false`.

---

## 4. First-Run Prerequisite Installer

At script start, **before** importing any Microsoft modules:

1. Check `$PSVersionTable.PSVersion.Major -ge 7`. If not, print clear instruction and exit.
2. For each required module: check `Get-Module -ListAvailable -Name X` against pinned version.
3. If any module is missing or wrong version:
   - Show summary: "The following modules need to be installed/updated: ..."
   - Prompt for consent: `[Y/n]`
   - Install each with `Install-Module -RequiredVersion ... -Scope CurrentUser -Force` (note: ExchangeOnlineManagement uses `-RequiredVersion 3.6.0`; others install latest)
   - On completion, print: "PowerShell must be restarted for module changes to take effect. Please exit and re-run the script."
   - Exit cleanly. Do **not** attempt to proceed in the same session.
4. If all modules are present at correct versions: skip install, proceed to launch.

**Reason for forced restart:** PowerShell cannot reliably swap loaded module versions in the same session. Trying to proceed leads to confusing errors.

---

## 5. TUI Design (Spectre.Console)

### Loading Spectre

Install via `PwshSpectreConsole` module (which bundles `Spectre.Console.dll`). Then in script:
```powershell
Add-Type -Path "<path-to-Spectre.Console.dll resolved from PwshSpectreConsole module location>"
```
Use the raw `[Spectre.Console.AnsiConsole]::...` API directly. Do not use the PwshSpectreConsole wrapper cmdlets.

### Visual style

- Title panel at top with tool name + version
- Color-coded status: green for success, yellow for warnings, red for failures, cyan for info, gray for in-progress
- Use `Spectre.Console.Rule` for section dividers
- Use `Spectre.Console.Panel` for confirmation screens and summaries
- Use `Spectre.Console.Progress` or `Status` for long-running operations (one progress line per step)
- Use `Spectre.Console.Table` for the metadata snapshot display and the final summary

### Main menu (after auth)

```
What would you like to do?
> Offboard user (Flow v1 - full)
  Offboard user (Flow Lite - disable + hide only)
  Exit
```

Selectable with arrow keys + Enter. Use Spectre's `SelectionPrompt`.

### User picker

After flow selection: use `Out-ConsoleGridView` (from `Microsoft.PowerShell.ConsoleGuiTools`) piped from `Get-MgUser -All -Property DisplayName,UserPrincipalName,Mail,JobTitle,Department -Top 999`. Admin selects the target user from the filterable grid.

For Flow v1 (which needs a target/manager for OneDrive + mailbox delegation): after target user is selected, show the same picker again to select the target user (the person who will inherit access).

### Confirmation screen

Display in a panel:
- Target user UPN, display name, department, manager
- Selected flow
- List of every step that will be executed
- "Dry run: YES/NO"
- Generated random 4-character confirmation code (uppercase letters + digits, e.g. `K3X9`)
- Prompt: "Type the code above exactly to proceed (or anything else to cancel):"

If input does not match exactly: cancel, return to main menu, log nothing.

### Dry-run toggle

Before the confirmation screen, ask: "Run as dry-run? (no changes will be made) [Y/n]"

In dry-run mode:
- Every step logs what it *would* do
- No Graph or Exchange write operations are executed
- Read operations (metadata snapshot) still run
- Audit log is still written, marked as `"dryRun": true`
- Webhook is still posted, marked as dry-run

### Per-step progress display

For each step in the flow, show:
```
[1/12] Capturing user metadata snapshot... ✓ (1.2s)
[2/12] Disabling sign-in...                ✓ (0.8s)
[3/12] Revoking active sessions...         ✗ FAILED — InsufficientPrivileges
[4/12] Resetting password to random...     ✓ (0.5s)
...
```

### Final summary

After all steps complete (or the flow halts), show a Spectre table:

| # | Step | Status | Duration | Notes |
|---|---|---|---|---|
| 1 | Capture metadata | Success | 1.2s | |
| 2 | Disable sign-in | Success | 0.8s | |
| 3 | Revoke sessions | Failed | 0.3s | InsufficientPrivileges |

Plus a footer panel:
- Total duration
- Steps succeeded / failed / skipped
- Path to local log folder
- Webhook delivery status
- Reminder if any failures: "Manual cleanup may be needed for failed steps. See log for details."

---

## 6. Flow Definitions

### Flow v1 (Full Offboarding) — execute in this exact order

| # | Step | Critical? | Cmdlet(s) |
|---|---|---|---|
| 1 | Capture user metadata snapshot (UPN, displayName, manager, department, all group memberships, all license assignments, admin role assignments, MFA methods, mailbox info) | **Halt on fail** | `Get-MgUser`, `Get-MgUserMemberOf`, `Get-MgUserLicenseDetail`, `Get-MgUserAuthenticationMethod`, `Get-Mailbox`, `Get-MgRoleManagementDirectoryRoleAssignment` (filtered by principalId) |
| 2 | Disable sign-in (`AccountEnabled = false`) | **Halt on fail** | `Update-MgUser -AccountEnabled:$false` |
| 3 | Revoke all active sessions | Continue on fail | `Revoke-MgUserSignInSession` |
| 4 | Remove from admin roles | Continue on fail (per role) | `Remove-MgRoleManagementDirectoryRoleAssignment` for each |
| 5 | Remove all MFA methods | Continue on fail (per method) | `Remove-MgUserAuthenticationPhoneMethod`, `Remove-MgUserAuthenticationMicrosoftAuthenticatorMethod`, `Remove-MgUserAuthenticationFido2Method`, etc. — iterate through all method types |
| 6 | Remove from all groups (M365, security, distribution, Teams) | Continue on fail (per group) | For Graph-managed groups: `Remove-MgGroupMemberByRef`. For mail-enabled distribution groups: use `Remove-DistributionGroupMember` from Exchange module. |
| 7 | Hide from GAL | Continue on fail | `Set-Mailbox -HiddenFromAddressListsEnabled $true` |
| 8 | Set mailbox retention to 3650 days | Continue on fail | `Set-Mailbox -RetainDeletedItemsFor 3650.00:00:00` (or `Set-MailboxRetentionPolicy` if using policy-based — confirm during build which applies) |
| 9 | Convert mailbox to shared | **Halt on fail** (subsequent steps depend on this) | `Set-Mailbox -Type Shared` |
| 10 | Delegate shared mailbox to target user (FullAccess + SendAs) | Continue on fail | `Add-MailboxPermission -AccessRights FullAccess -AutoMapping $true`, `Add-RecipientPermission -AccessRights SendAs` |
| 11 | Add target user as owner on source OneDrive | Continue on fail | Graph: grant target user `write` permission on source user's drive root. Use `New-MgDriveRootPermission` or equivalent — confirm exact cmdlet during build. |
| 12 | Remove all licenses | Continue on fail (per license) | `Set-MgUserLicense -AddLicenses @() -RemoveLicenses <skuId list>` — must be last because mailbox conversion (step 9) requires license to still be assigned |

### Flow Lite — execute in this exact order

| # | Step | Critical? |
|---|---|---|
| 1 | Capture user metadata snapshot | **Halt on fail** |
| 2 | Disable sign-in | **Halt on fail** |
| 3 | Revoke all active sessions | Continue on fail |
| 4 | Remove all MFA methods | Continue on fail (per method) |
| 5 | Hide from GAL | Continue on fail |
| 6 | Set mailbox retention to 3650 days | Continue on fail |

Flow Lite does NOT touch: groups, admin roles, mailbox conversion, OneDrive, licenses. The user remains licensed and a normal mailbox owner — they're just locked out and hidden.

---

## 7. Failure Handling

**Per-step pattern:**

```powershell
$stepResult = @{
    stepNumber = N
    name = "..."
    status = "pending"  # pending | success | failure | skipped
    startedAt = $null
    completedAt = $null
    durationMs = $null
    error = $null
    details = @{}
}

try {
    $stepResult.startedAt = Get-Date
    # actual operation
    $stepResult.status = "success"
} catch {
    $stepResult.status = "failure"
    $stepResult.error = @{
        message = $_.Exception.Message
        type = $_.Exception.GetType().FullName
        stackTrace = $_.ScriptStackTrace
    }
    if ($step.critical) {
        # halt remainder of flow
        $haltFlow = $true
    }
} finally {
    $stepResult.completedAt = Get-Date
    $stepResult.durationMs = ($stepResult.completedAt - $stepResult.startedAt).TotalMilliseconds
    $auditLog.steps += $stepResult
    Update-Display $stepResult
}
```

**Critical-step halt behavior:**
- Steps marked "Halt on fail" stop the entire flow if they fail
- Remaining steps are marked `status = "skipped"` with `details.reason = "previous critical step failed"`
- Summary still displays, audit log still writes, webhook still posts

**Non-critical step failures:** logged, displayed red, flow continues.

**Per-item failures (e.g. removing 5 groups, 3 succeed and 2 fail):** the step itself is marked "partial" — record per-item results in `step.details.items[]`. Display: `✓ Removed from groups (3/5 succeeded — 2 failed, see log)`.

---

## 8. Audit Log

### Folder structure

Relative to script location:
```
./logs/
  2026-04-28_14-32-15_user@company.com/
    audit.json
    console.log
```

Folder name format: `YYYY-MM-DD_HH-mm-ss_<targetUserUpn>`.

`console.log` = full raw stdout/stderr captured during the run (use `Start-Transcript` / `Stop-Transcript`).

### audit.json schema

```json
{
  "schemaVersion": "1.0",
  "runId": "uuid-v4",
  "tool": {
    "name": "ITOps Offboarding Console",
    "version": "1.0.0"
  },
  "startedAt": "2026-04-28T14:32:15Z",
  "completedAt": "2026-04-28T14:34:50Z",
  "durationMs": 154832,
  "dryRun": false,
  "flow": "v1",  // or "lite"
  "initiator": {
    "upn": "priya@company.com",
    "displayName": "Priya Singh",
    "tenantId": "abc-123-...",
    "tenantName": "company.onmicrosoft.com"
  },
  "target": {
    "upn": "gaurav@company.com",
    "id": "user-object-id",
    "displayName": "Gaurav K",
    "manager": { "upn": "...", "displayName": "..." },
    "department": "Engineering"
  },
  "delegateTarget": {
    "upn": "manager@company.com",
    "id": "user-object-id"
  },
  "metadataSnapshot": {
    "groups": [...],
    "licenses": [...],
    "adminRoles": [...],
    "mfaMethods": [...],
    "mailbox": {...}
  },
  "steps": [
    {
      "stepNumber": 1,
      "name": "Capture user metadata snapshot",
      "status": "success",
      "critical": true,
      "startedAt": "...",
      "completedAt": "...",
      "durationMs": 1234,
      "error": null,
      "details": {}
    }
    // ... one entry per step
  ],
  "summary": {
    "totalSteps": 12,
    "succeeded": 11,
    "failed": 1,
    "skipped": 0,
    "partial": 0,
    "overallStatus": "completed_with_errors"  // success | completed_with_errors | halted | cancelled
  },
  "webhook": {
    "configured": true,
    "url": "https://...",
    "delivered": true,
    "responseCode": 200,
    "deliveredAt": "..."
  }
}
```

---

## 9. Webhook

**URL source:** environment variable `ITOPS_WEBHOOK_URL`. If unset, webhook is silently skipped (audit-log-only run). If set, used as-is.

**Method:** `POST`, `Content-Type: application/json`.

**Payload:** the entire `audit.json` document. n8n will receive and process. No special envelope, no authentication header (assume the webhook URL itself is the secret — n8n webhooks have unguessable URLs).

**Timing:** post once, at end of run, after all steps complete. Do not stream per-step.

**Failure handling:** if POST fails (network, non-2xx response): log to console, write failure detail to `audit.json` `webhook.delivered = false`, do NOT halt the run, do NOT retry. The local log is the source of truth; webhook is best-effort delivery for centralization.

**Timeout:** 10 seconds.

---

## 10. Tenant Confirmation Screen

After `Connect-MgGraph` succeeds and before showing the main menu, display a Spectre panel:

```
┌─ Signed in ──────────────────────────────────┐
│                                              │
│  Admin:   priya@company.com                  │
│  Tenant:  Company Pty Ltd                    │
│           company.onmicrosoft.com            │
│           (id: abc-123-def-...)              │
│                                              │
│  Is this the correct tenant? [y/N]           │
└──────────────────────────────────────────────┘
```

If `n` or anything other than `y` (case-insensitive): disconnect and exit cleanly with message "Cancelled by user."

If `y`: proceed to Exchange connect, then main menu.

To get tenant display name: `Get-MgOrganization | Select -First 1 -ExpandProperty DisplayName`.

---

## 11. Script Structure

Single file `offboard.ps1`. Suggested top-to-bottom layout:

```
1. Header comment block (purpose, version, requires)
2. #Requires statement / version check
3. Constants & pinned versions (one place to update)
4. Module manifest (which modules + which versions)
5. Prerequisite check & install function
6. Spectre.Console loader
7. Helper functions:
   - logging (write to console.log + audit object simultaneously)
   - safe Graph/Exchange call wrappers with error capture
   - Spectre rendering helpers (panels, tables, progress)
   - audit log writer
   - webhook poster
8. Step implementations (one function per step, each takes
   $context object and returns a step-result object)
9. Flow definitions (arrays of step references in order)
10. Auth functions (Connect-Graph, Connect-Exchange, tenant confirm)
11. Main menu / orchestration
12. Entry point at bottom (calls main)
```

Aim for clarity over cleverness. AI is doing the typing — verbosity that aids readability is fine.

---

## 12. Things to Verify Before Calling v1 Done

Run through this checklist on a test user (an unused account in the production tenant, or a test tenant if available):

1. Fresh `pwsh` install with no modules → script installs everything, prompts restart, restarts cleanly
2. Second run with everything installed → no install prompt, jumps to auth
3. `Connect-MgGraph` opens browser on macOS, admin signs in, returns to terminal
4. Tenant confirmation screen displays correctly
5. `Connect-ExchangeOnline` opens browser, admin signs in
6. Main menu navigates with arrow keys
7. User picker displays and is filterable
8. Dry-run mode runs Flow v1 against test user with no actual changes (verify in Microsoft admin center afterward)
9. Live Flow Lite against test user works end-to-end
10. Live Flow v1 against test user works end-to-end
11. Audit log JSON is well-formed and complete
12. Webhook POST succeeds against a test n8n endpoint
13. Console log captures full transcript including Spectre output (note: Spectre's ANSI codes will be in the log — acceptable)
14. Force a failure mid-flow (e.g. remove a Graph permission temporarily) — verify the flow continues for non-critical, halts for critical
15. Same script works on Windows pwsh 7
16. Confirmation code rejects wrong input, accepts correct input

---

## 13. Known Pitfalls / Things Not to Do

- **Do not use `-UseDeviceCode` or `-Device` anywhere.** Browser auth only.
- **Do not auto-upgrade `ExchangeOnlineManagement` past 3.6.0.** Pin it.
- **Do not specify `-ClientId` on `Connect-MgGraph`.** Use the default (Microsoft Graph Command Line Tools).
- **Do not hardcode tenant ID.** Extract from context after sign-in.
- **Do not try to swap module versions in a running session.** Force a restart instead.
- **Do not retry the webhook.** Single best-effort attempt.
- **Do not log secrets/tokens to audit.json or console.log.** Token values, refresh tokens, etc. must never appear in logs.
- **Do not invoke any subprocess (`Start-Process`, `&`, `Invoke-Expression` on user input).** Pure PowerShell only.
- **Do not catch and swallow errors silently.** Every catch block logs, every failure surfaces in the summary.
- **Do not use `Write-Host` for status updates.** Route everything through the Spectre rendering helpers so console.log captures properly.
- **Do not perform any operation in dry-run mode that has side effects.** Read operations only; every write must be guarded by `if (-not $dryRun)`.
- **Do not ask for the target user's email by typing.** Always use `Out-ConsoleGridView` for user selection. Typing leads to mistakes. The confirmation code at the end is the final gate.

---

## 14. Future (Not v1, Do Not Build Now)

For context only, so the architecture doesn't paint into a corner:

- Migrate to dedicated app registration (Path B) for clean audit trail
- Self-update mechanism: script checks GitHub for newer version on launch, downloads, replaces self
- GitHub release-based module distribution (verified checksums)
- Code signing (Authenticode for Windows, notarization for Mac)
- Additional flows beyond offboarding (onboarding, role changes, group management, etc.)
- Two-person approval mode for destructive actions
- Server-side webhook receiver with retention + searchable audit log
- Restrict required role from Global Admin to specific role bundle (Exchange + User + Groups + SharePoint admins)

---

## End of Brief

Build v1. Confirm questions inline if anything is ambiguous before writing code. Keep the script readable. Pin versions. Browser auth only. Dry-run from day one.
