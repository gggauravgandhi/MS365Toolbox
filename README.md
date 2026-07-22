# ITOps Offboarding Console

A single-file PowerShell tool that offboards Microsoft 365 users — disabling their
account, locking them out of every session, stripping their access, and handing their
mailbox and files to someone else.

It runs as a menu-driven console app. You do not need to know PowerShell to use it:
you pick options from a list with the arrow keys, and it asks before it changes anything.

Everything it does is written to a log folder on your machine, so there is always a
record of what happened to whom.

---

## Table of contents

- [Before you start](#before-you-start)
- [The three ways to run it](#the-three-ways-to-run-it)
- [What happens every time you start (all modes)](#what-happens-every-time-you-start-all-modes)
- [Mode 1 — Interactive, Flow v1 (full offboarding)](#mode-1--interactive-flow-v1-full-offboarding)
- [Mode 2 — Interactive, Flow Lite (disable + hide only)](#mode-2--interactive-flow-lite-disable--hide-only)
- [Mode 3 — Batch from a file (many users at once)](#mode-3--batch-from-a-file-many-users-at-once)
- [What each step actually does](#what-each-step-actually-does)
- [Dry run — practising safely](#dry-run--practising-safely)
- [Where the logs go](#where-the-logs-go)
- [Optional: send results to a webhook](#optional-send-results-to-a-webhook)
- [Safety features](#safety-features)
- [Troubleshooting](#troubleshooting)
- [Things to check before first use](#things-to-check-before-first-use)

---

## Before you start

**You need:**

| Requirement | Notes |
|---|---|
| PowerShell 7.0 or newer | Works on macOS and Windows. Check with `pwsh --version`. |
| A Global Administrator account | In the Microsoft 365 tenant you are offboarding from. |
| A web browser | Sign-in happens in the browser, twice. |
| Internet access | It talks to Microsoft Graph and Exchange Online. |

**PowerShell modules** are handled for you. The first time you run the tool it checks
which Microsoft modules are installed. If any are missing it lists them and asks:

```
  Install now? [Y/n]
```

Press Enter to accept. It installs them for your user account only (nothing system-wide),
then continues. Say no and it exits without changing anything.

> One module, `ExchangeOnlineManagement`, is deliberately locked to version **3.6.0**.
> Newer 3.7.x versions have a sign-in bug on macOS. Do not change this pin unless someone
> has tested the newer version on a Mac.

---

## The three ways to run it

| # | Mode | Command | Use it when |
|---|---|---|---|
| 1 | Interactive, **Flow v1** | `pwsh -File ./offboard.ps1` → pick "Flow v1" | One person is leaving for good. Full cleanup. |
| 2 | Interactive, **Flow Lite** | `pwsh -File ./offboard.ps1` → pick "Flow Lite" | You need someone locked out *right now*, but not stripped. |
| 3 | **Batch** from a file | `pwsh -File ./offboard.ps1 -CsvPath ./users.txt` | Several people are leaving at once. Always runs Flow v1. |

Run all of these from inside the folder that contains `offboard.ps1`.

---

## What happens every time you start (all modes)

These five things happen before you get to do anything, no matter which mode you use.

**Step 1 — Module check.**
It confirms the required PowerShell modules are installed at the right versions, and
offers to install anything missing (see above).

**Step 2 — Title banner.**
You see the tool name and version. This confirms it started correctly.

**Step 3 — Sign in to Microsoft Graph.**
A browser window opens. Sign in with your Global Administrator account and accept the
permission prompt. This is what lets the tool read and change user accounts.

**Step 4 — Confirm the tenant. ← read this one carefully.**
It shows you which organisation you just signed in to:

```
╭─Signed In──────────────────────────────╮
│  Admin:   you@yourcompany.com          │
│  Tenant:  Your Company Ltd             │
│           yourcompany.onmicrosoft.com  │
│           (id: 00000000-0000-...)      │
╰────────────────────────────────────────╯

Is this the correct tenant? [y/N]: 
```

This is your protection against offboarding someone in the wrong organisation. Read the
tenant name. Type `y` only if it is right. Anything else exits immediately.

**Step 5 — Sign in to Exchange Online.**
A second browser window opens. **Use the same account as before.** This is what lets the
tool convert mailboxes and grant mailbox access. Two sign-ins is normal and expected —
Microsoft treats email and directory as separate services.

Once both sign-ins finish, the tool is ready.

---

## Mode 1 — Interactive, Flow v1 (full offboarding)

The complete treatment for someone who has left the company. **12 steps.**

```bash
pwsh -File ./offboard.ps1
```

**Step 1 — Choose the flow.**
At the main menu, use the arrow keys to select:

```
> Offboard user (Flow v1   — full 12-step offboarding)
  Offboard user (Flow Lite — disable + hide only)
  Exit
```

**Step 2 — Choose the person leaving.**
A grid of everyone in your tenant appears, showing name, email, department, and job title.
Use the **arrow keys** to move, **type** to filter the list, **Enter** to select, or
**Escape** to cancel and go back to the menu. This is the person who will be offboarded.

**Step 3 — Choose who inherits their stuff.**
A second grid appears. Pick the person who should receive the leaver's **mailbox and
OneDrive files** — usually their manager or a teammate. The leaver is excluded from this
list, so you cannot accidentally pick them. Pressing Escape here cancels the run.

**Step 4 — Choose real run or dry run.**

```
Choose mode:
> Live run  (changes will be made)
  Dry run   (read-only — nothing changes)
```

If you are unsure, pick dry run first. See [Dry run](#dry-run--practising-safely).

**Step 5 — Confirm with a typed code.**
A summary panel appears showing the leaver, the delegate, their manager, and every step
about to run. Below it is a random 4-character code, for example `K7QM`. Type it exactly
(it is case-sensitive) and press Enter.

Type anything else — or just press Enter — and the run is cancelled. This exists so you
cannot offboard someone by holding down the Enter key.

**Step 6 — The 12 steps run.**
Each step prints a line as it finishes, with a tick or a cross. Steps that need Microsoft
to respond may take a few seconds each. See
[what each step does](#what-each-step-actually-does).

If a step marked **critical** fails (steps 1, 2, or 8), the tool stops and marks all
remaining steps as skipped. Non-critical failures are recorded and the run carries on.

**Step 7 — Summary and logs.**
You get a final table of every step and its result, plus the path to the log folder for
this run. If a webhook is configured, the results are posted there too.

**Step 8 — Back to the menu.**
You return to the main menu and can offboard someone else, or choose Exit. On exit it
signs you out of both services.

---

## Mode 2 — Interactive, Flow Lite (disable + hide only)

A fast lockout. Use this when someone must lose access immediately but you are not ready
to dismantle their account — a suspension, a security incident, or a last day where the
paperwork is not finished. **5 steps.**

Flow Lite deliberately **does not** touch their groups, licences, mailbox, files, admin
roles, or manager. Nothing is handed to anyone else.

```bash
pwsh -File ./offboard.ps1
```

**Step 1 — Choose the flow.** Select `Offboard user (Flow Lite — disable + hide only)`.

**Step 2 — Choose the person.** Same searchable list as Flow v1.

**Step 3 — No delegate is asked for.** Flow Lite hands nothing over, so this prompt is
skipped entirely.

**Step 4 — Choose real run or dry run.** Same as Flow v1.

**Step 5 — Confirm with the typed 4-character code.** Same as Flow v1.

**Step 6 — The 5 steps run:**

1. Capture a snapshot of the account *(critical)*
2. Disable sign-in *(critical)*
3. Revoke all active sessions
4. Remove all MFA methods
5. Hide from the address book

**Step 7 — Summary and logs.** Same as Flow v1.

> The menu label reads "6 steps" — that is out of date. It runs 5. A mailbox-retention
> step was removed because your organisation-wide retention policy already covers it.

---

## Mode 3 — Batch from a file (many users at once)

Offboards a list of people one after another, each with **Flow v1**. There is no menu in
this mode — you point it at a file and it goes.

### First, make your list

A plain text file with one email address per line:

```
first.person@example.com
second.person@example.com
third.person@example.com
```

Or a CSV with a header — the column may be named `Email`, `UserPrincipalName`, `UPN`, or `Mail`:

```csv
Email,Department
first.person@example.com,Sales
second.person@example.com,Engineering
```

Blank lines and lines starting with `#` are ignored. Duplicate addresses are removed
automatically, so listing someone twice is harmless.

### Then run it

```bash
pwsh -File ./offboard.ps1 -CsvPath ./users.txt
```

Add `-DryRun` to force a practice run without being asked:

```bash
pwsh -File ./offboard.ps1 -CsvPath ./users.txt -DryRun
```

### What happens

**Step 1 — The file is read.** It reports how many addresses it found.

**Step 2 — Every address is looked up in the directory.**
Addresses that do not match a real user are set aside and listed separately as
**unresolved**. They are skipped, not guessed at. If none of them resolve, the tool stops
here and does nothing.

**Step 3 — A delegate is chosen automatically for each person.**
This is the key difference from interactive mode — you are not asked person by person:

- If the leaver **has a manager** in the directory, the manager becomes the delegate and
  inherits their mailbox and OneDrive.
- If they **have no manager**, a configured fallback address is used instead.

The confirmation screen shows you which delegate each person got, and whether it came
from their manager or the fallback. **Read this table before confirming** — it is your
only chance to catch a wrong delegate.

**Step 4 — Dry run or real run.** If you did not pass `-DryRun` on the command line, it
asks you now, once, for the whole batch.

**Step 5 — One confirmation for the whole batch.**
A table of every person, their delegate, and any unresolved addresses, followed by the
4-character code to type. This is asked **once**, not per person.

**Step 6 — Each person is offboarded in turn.**
For every user: a fresh log folder, all 12 Flow v1 steps, its own summary, and its own
webhook post. A failure on one person does not stop the rest — that person is marked as
failed and the batch moves on.

**Step 7 — Roll-up.**
At the end you get one table: every person, their final status, and their log folder,
plus the list of addresses that never resolved.

---

## What each step actually does

Plain-language descriptions of the 12 Flow v1 steps. **Critical** steps stop the whole run
if they fail; the rest just get recorded and the run continues.

| # | Step | What it means | Critical |
|---|---|---|---|
| 1 | Capture metadata snapshot | Records their groups, licences, admin roles, MFA methods, mailbox, and manager **before** anything changes. This is your record of what they had. | ✅ |
| 2 | Disable sign-in | Blocks the account. They can no longer log in anywhere. | ✅ |
| 3 | Revoke active sessions | Kicks out any session already signed in — phones, browsers, Teams. Without this, an open session can keep working for hours. | |
| 4 | Remove from admin roles | Strips administrator privileges. | |
| 5 | Remove all MFA methods | Deletes their registered phone, authenticator app, security keys, and so on. | |
| 6 | Remove from all groups | Removes them from every group they were manually added to. Groups with **dynamic membership** are skipped — those are controlled by rules, not membership lists, and Microsoft will not allow manual removal. | |
| 7 | Hide from GAL | Hides them from the company address book so nobody emails them by accident. | |
| 8 | Convert mailbox to shared | Turns their mailbox into a shared mailbox. This preserves all the email **and** frees up the licence. | ✅ |
| 9 | Delegate shared mailbox | Gives the delegate **Full Access** (the mailbox appears automatically in their Outlook) and **Send As** (they can reply from the old address). | |
| 10 | Grant OneDrive access | Gives the delegate write access to the leaver's OneDrive files. Skipped safely if the person never used OneDrive. | |
| 11 | Remove all licences | Frees up their paid licences so you stop being billed. | |
| 12 | Remove reporting manager | Clears the manager link on their account. The old manager stays in the step 1 snapshot for the record. | |

Flow Lite runs only steps 1, 2, 3, 5, and 7 from this table.

---

## Dry run — practising safely

Dry run walks through **every single step** and talks to Microsoft to read information,
but never writes a change. Nothing is disabled, nothing is removed, nobody loses access.

Use it to:

- See exactly which steps would run and in what order
- Confirm you picked the right person and the right delegate
- Check a batch file resolves to the people you expected
- Show a colleague what the tool will do before you do it

Steps that would have made a change are marked `dry-run` in the summary and in the log,
so a dry-run log is never mistaken for a real one.

**Recommendation:** for batches, always dry-run first. Read the delegate table. Then run
it for real.

---

## Where the logs go

Every run — including dry runs — creates its own folder next to the script:

```
logs/
└── 2026-07-22_14-30-05_someone_example.com/
    ├── audit.json      ← structured record of the run
    └── console.log     ← everything that appeared on screen
```

The folder name is the date, the time, and the person's email address.

**`audit.json`** is the one that matters for record-keeping. It contains who ran it, which
tenant, who was offboarded, the full before-snapshot (their groups, licences, roles, MFA,
manager), every step with its result and any error message, and whether it was a dry run.

**In batch mode each person gets their own folder** — so ten users means ten folders.

Keep these. If anyone ever asks "what exactly did we remove from this person's account
and when", the answer is in `audit.json`.

---

## Optional: send results to a webhook

If you want each run's results posted to another system — a ticketing tool, a Slack
relay, an internal API — set an environment variable before starting:

```bash
export ITOPS_WEBHOOK_URL="https://your-endpoint.example.com/offboard"
pwsh -File ./offboard.ps1
```

The tool posts the same content as `audit.json` once the flow finishes. In batch mode it
posts once per person.

If the variable is not set, this is skipped silently — the tool works perfectly well
without it. If the post fails, the failure is recorded in the log and the run is still
considered complete; your offboarding is not undone by a webhook problem.

---

## Safety features

Things that exist specifically to stop mistakes:

- **Tenant confirmation** — you must confirm the organisation name before anything runs.
- **Typed 4-character code** — no offboarding by reflex-pressing Enter.
- **Dry run** — full rehearsal with zero writes.
- **Before-snapshot first** — step 1 records what they had before step 2 changes anything.
- **Critical-step halt** — if the account cannot be disabled or the mailbox cannot be
  converted, the run stops rather than half-finishing.
- **Delegate cannot be the leaver** — they are filtered out of the delegate list.
- **Batch failures are isolated** — one person failing does not stop the others.
- **Unresolved addresses are skipped, never guessed** — and reported to you.
- **Always signs out** — Graph and Exchange sessions are disconnected on every exit path,
  including crashes.

---

## Troubleshooting

**"Two browser windows opened — is that right?"**
Yes. One for Microsoft Graph, one for Exchange Online. Use the same admin account for both.

**"It says a module needs installing."**
Press Enter to accept. It only installs for your user account.

**"A step failed but the run continued."**
That step was non-critical. The error is in the summary table and in `audit.json`. Common
harmless ones: the person never used OneDrive (step 10), or they belong to a dynamic group
that cannot be edited by hand (step 6).

**"The run stopped partway and everything after says skipped."**
A critical step failed — step 1, 2, or 8. Check the error in the summary, fix the cause,
and run again. Re-running after a halt at step 1, 2, or 8 is safe, because the later steps
never ran.

**"Can I re-run someone who was already fully offboarded?"**
Yes, and most steps will just succeed again — step 1 takes a fresh snapshot, so the
remove-groups, remove-roles and remove-licences steps simply find nothing left to remove.
The exception is **step 9 (delegate shared mailbox)**: if the delegate already has Full
Access and Send As, Exchange reports an "existing permission entry" error and the step is
marked *partial*. That is expected on a repeat run and means the delegate already has the
access — not that anything is broken.

**"An address in my batch file was skipped."**
It did not match any user in the directory. Check for typos, and check whether the person
uses a different primary address than the one you listed.

**"Someone in the batch got the wrong delegate."**
In batch mode the delegate is their manager, or the fallback address if they have no
manager. Set the manager correctly in Microsoft 365 first, or offboard that person
interactively so you can pick the delegate by hand.

**"It says the tenant is wrong."**
Answer `N`. You are signed in to the wrong organisation. Sign out of Microsoft in your
browser, then run the tool again.

---

## Things to check before first use

**The batch fallback delegate address.** When a batch user has no manager, their mailbox
and OneDrive go to the address set at the top of `offboard.ps1`:

```powershell
$script:BATCH_DELEGATE_FALLBACK = 'archives@bhiveworkspace.com'
```

Confirm this is a real, monitored mailbox in your tenant before running a batch. If the
address does not exist, steps 9 and 10 will fail for every manager-less user in the batch
and their mail and files will not be handed to anyone.

**Do a dry run first.** On one user, interactively, before you trust it with a batch.
