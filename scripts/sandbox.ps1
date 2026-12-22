#Requires -Version 5.1
<#
.SYNOPSIS
  Create, seed, inspect, and reset PR Pulse sandbox scenarios.

.EXAMPLE
  .\scripts\sandbox.ps1 setup
  .\scripts\sandbox.ps1 seed
  .\scripts\sandbox.ps1 seed -Only ready
  .\scripts\sandbox.ps1 status
  .\scripts\sandbox.ps1 flip running failure
  .\scripts\sandbox.ps1 reset
#>
[CmdletBinding()]
param(
  [Parameter(Position = 0, Mandatory = $true)]
  [ValidateSet('setup', 'seed', 'status', 'flip', 'reset')]
  [string]$Command,

  [Parameter(Position = 1)]
  [string]$Scenario,

  [Parameter(Position = 2)]
  [ValidateSet('pending', 'success', 'failure', 'error')]
  [string]$StatusState = 'failure',

  [string]$Only,
  [string]$Owner = 'nsdilshan',
  [string]$Repo = 'pr-pulse-sandbox',
  [switch]$IncludeStale,
  [switch]$SkipRuleset
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Script:RepoRoot = Resolve-Path (Join-Path $PSScriptRoot '..')
$Script:FullName = "$Owner/$Repo"
$Script:ExpectedLogin = 'nsdilshan'
$Script:FixtureTag = 'fixture-base'
$Script:HoldContext = 'sandbox-hold'
$Script:BranchPrefix = 'scenario/'

function Write-Step([string]$Message) {
  Write-Host ""
  Write-Host "==> $Message" -ForegroundColor Cyan
}

function Write-Ok([string]$Message) {
  Write-Host "    OK  $Message" -ForegroundColor Green
}

function Write-WarnLine([string]$Message) {
  Write-Host "    WARN  $Message" -ForegroundColor Yellow
}

function Write-Fail([string]$Message) {
  Write-Host "    FAIL  $Message" -ForegroundColor Red
}

function Assert-GhLogin {
  $login = (gh api user --jq .login).Trim()
  if ($login -ne $Script:ExpectedLogin) {
    throw "Active gh account is '$login'. Switch to '$Script:ExpectedLogin' (gh auth switch) before continuing."
  }
  Write-Ok "Authenticated as $login"
  return $login
}

function Invoke-Git([string[]]$GitArgs) {
  # Pass args as an explicit array so flags like -D / --ff-only are not bound as PowerShell parameters.
  $prevEap = $ErrorActionPreference
  $code = 0
  try {
    $ErrorActionPreference = 'Continue'
    $output = & git -C $Script:RepoRoot @GitArgs 2>&1
    $code = $LASTEXITCODE
    foreach ($line in @($output)) {
      Write-Host "$line"
    }
  } finally {
    $ErrorActionPreference = $prevEap
  }
  if ($code -ne 0) {
    throw "git $($GitArgs -join ' ') failed with exit code $code"
  }
}

function Invoke-Gh([string[]]$GhArgs) {
  $prevEap = $ErrorActionPreference
  $code = 0
  try {
    $ErrorActionPreference = 'Continue'
    $output = & gh @GhArgs 2>&1
    $code = $LASTEXITCODE
    foreach ($line in @($output)) {
      Write-Host "$line"
    }
  } finally {
    $ErrorActionPreference = $prevEap
  }
  if ($code -ne 0) {
    throw "gh $($GhArgs -join ' ') failed with exit code $code"
  }
}

function Get-Json {
  param([Parameter(Mandatory = $true)][string]$Text)
  if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
  # Windows PowerShell 5.1 ConvertFrom-Json fails on integers > Int32.MaxValue.
  $safe = [regex]::Replace($Text, ':(\d{10,})', ':"$1"')
  return $safe | ConvertFrom-Json
}

function Get-JsonArray {
  param([AllowNull()][object]$Text)
  if ($null -eq $Text) { return , @() }
  $raw = if ($Text -is [string]) { $Text.Trim() } else { ([string]$Text).Trim() }
  # PS 5.1: ConvertFrom-Json '[]' returns $null; @( $null ) looks like a 1-element array.
  if ([string]::IsNullOrWhiteSpace($raw) -or $raw -eq '[]') { return , @() }
  $parsed = Get-Json $raw
  if ($null -eq $parsed) { return , @() }
  # Unary comma prevents PowerShell from unrolling a single-element array on return.
  return , @($parsed)
}

function Get-OpenScenarioPrs {
  $raw = gh pr list --repo $Script:FullName --state open --limit 100 --json number,title,headRefName,isDraft,url,author
  $prs = Get-JsonArray $raw
  return @($prs | Where-Object { $null -ne $_ -and $_.headRefName -like "$($Script:BranchPrefix)*" })
}

function Find-PrByBranch([string]$Branch) {
  $raw = gh pr list --repo $Script:FullName --state open --head $Branch --json number,title,url,isDraft,headRefName
  $prs = Get-JsonArray $raw
  if ($prs.Count -gt 0 -and $null -ne $prs[0]) { return $prs[0] }
  return $null
}

function Wait-WorkflowRun {
  param(
    [Parameter(Mandatory = $true)][string]$Workflow,
    [int]$TimeoutSec = 300
  )
  $deadline = (Get-Date).AddSeconds($TimeoutSec)
  Start-Sleep -Seconds 3
  while ((Get-Date) -lt $deadline) {
    $prevEap = $ErrorActionPreference
    try {
      $ErrorActionPreference = 'Continue'
      $raw = & gh run list --repo $Script:FullName --workflow $Workflow --limit 5 --json databaseId,status,conclusion,createdAt,event,displayTitle,headBranch 2>&1 | Out-String
    } finally {
      $ErrorActionPreference = $prevEap
    }
    $runs = Get-JsonArray $raw
    $run = $null
    foreach ($candidate in $runs) {
      if ($null -ne $candidate -and [string]$candidate.event -eq 'workflow_dispatch') {
        $run = $candidate
        break
      }
    }
    if ($null -eq $run) {
      Start-Sleep -Seconds 3
      continue
    }
    if ([string]$run.status -eq 'completed') {
      if ([string]$run.conclusion -ne 'success') {
        throw "Workflow '$Workflow' concluded with '$($run.conclusion)'. Inspect: gh run view $($run.databaseId) --repo $Script:FullName"
      }
      Write-Ok "Workflow '$Workflow' succeeded (run $($run.databaseId))"
      return $run
    }
    Start-Sleep -Seconds 4
  }
  throw "Timed out waiting for workflow '$Workflow' after ${TimeoutSec}s"
}

function Wait-CiOnBranch {
  param(
    [Parameter(Mandatory = $true)][string]$Branch,
    [ValidateSet('success', 'failure', 'any')][string]$Expect = 'any',
    [int]$TimeoutSec = 420
  )
  $deadline = (Get-Date).AddSeconds($TimeoutSec)
  Write-Host "    Waiting for CI on $Branch (expect=$Expect)..."
  while ((Get-Date) -lt $deadline) {
    $prevEap = $ErrorActionPreference
    try {
      $ErrorActionPreference = 'Continue'
      $raw = & gh run list --repo $Script:FullName --branch $Branch --workflow ci.yml --limit 5 --json databaseId,status,conclusion,headSha,createdAt 2>&1 | Out-String
    } finally {
      $ErrorActionPreference = $prevEap
    }
    $runs = Get-JsonArray $raw
    if ($runs.Count -eq 0 -or $null -eq $runs[0]) {
      Start-Sleep -Seconds 5
      continue
    }
    $run = $runs[0]
    $runStatus = [string]$run.status
    $runConclusion = [string]$run.conclusion
    $runId = [string]$run.databaseId
    if ($runStatus -ne 'completed') {
      Start-Sleep -Seconds 5
      continue
    }
    if ($Expect -eq 'success' -and $runConclusion -ne 'success') {
      throw "CI on $Branch concluded '$runConclusion' but success was required (run $runId)"
    }
    if ($Expect -eq 'failure' -and $runConclusion -eq 'success') {
      throw "CI on $Branch succeeded but failure was required (run $runId)"
    }
    Write-Ok "CI on $Branch completed ($runConclusion)"
    return $run
  }
  throw "Timed out waiting for CI on $Branch after ${TimeoutSec}s"
}

function Ensure-CleanWorktree {
  if (-not (Test-Path -LiteralPath (Join-Path $Script:RepoRoot '.git'))) {
    return
  }
  $prevEap = $ErrorActionPreference
  try {
    $ErrorActionPreference = 'Continue'
    $status = & git -C $Script:RepoRoot status --porcelain 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
      throw "git status failed: $status"
    }
  } finally {
    $ErrorActionPreference = $prevEap
  }
  if (-not [string]::IsNullOrWhiteSpace($status)) {
    throw "Working tree is dirty. Commit or stash changes before running sandbox commands.`n$status"
  }
}

function Checkout-MainSynced {
  Invoke-Git @('fetch','origin')
  Invoke-Git @('checkout','main')
  Invoke-Git @('pull','--ff-only','origin','main')
}

function New-ScenarioBranch {
  param(
    [Parameter(Mandatory = $true)][string]$Name,
    [string]$StartPoint = 'origin/main'
  )
  $branch = "$Script:BranchPrefix$Name"
  # Delete local branch if it exists
  $prevEap = $ErrorActionPreference
  try {
    $ErrorActionPreference = 'Continue'
    $local = & git -C $Script:RepoRoot branch --list $branch 2>&1 | Out-String
  } finally {
    $ErrorActionPreference = $prevEap
  }
  if (-not [string]::IsNullOrWhiteSpace($local)) {
    Invoke-Git @('branch','-D',$branch)
  }
  Invoke-Git @('checkout','-B',$branch,$StartPoint)
  # Avoid leaking any host-adjacent output into the caller's assignment.
  Write-Output $branch
}

function Commit-All([string]$Message) {
  Invoke-Git @('add','-A')
  $staged = & git -C $Script:RepoRoot diff --cached --name-only
  if ([string]::IsNullOrWhiteSpace($staged)) {
    Write-WarnLine "Nothing to commit for: $Message"
    return $false
  }
  Invoke-Git @('commit','-m',$Message)
  return $true
}

function Push-Branch([string]$Branch) {
  # Scenario branches are disposable fixtures; force push is intentional on re-seed.
  Invoke-Git @('push','-u','origin',$Branch,'--force')
}

function Open-Pr {
  param(
    [Parameter(Mandatory = $true)][string]$Branch,
    [Parameter(Mandatory = $true)][string]$Title,
    [Parameter(Mandatory = $true)][string]$Body,
    [switch]$Draft
  )
  $existing = Find-PrByBranch $Branch
  if ($null -ne $existing) {
    Write-Ok "PR already open for ${Branch}: #$($existing.number)"
    return $existing
  }
  $args = @(
    'pr', 'create',
    '--repo', $Script:FullName,
    '--base', 'main',
    '--head', $Branch,
    '--title', $Title,
    '--body', $Body
  )
  if ($Draft) { $args += '--draft' }
  $url = & gh @args
  if ($LASTEXITCODE -ne 0) {
    throw "Failed to open PR for $Branch"
  }
  $pr = Find-PrByBranch $Branch
  if ($null -eq $pr) {
    throw "PR for $Branch was created but could not be looked up"
  }
  Write-Ok "Opened PR #$($pr.number): $Title"
  return $pr
}

function Introduce-FailingTest {
  $testPath = Join-Path $Script:RepoRoot 'test\cart.test.js'
  $content = Get-Content -LiteralPath $testPath -Raw
  if ($content -match 'sandbox intentional failure') {
    return
  }
  $snippet = @'

  it('sandbox intentional failure - free shipping math', () => {
    // Intentionally wrong expectation so CI fails for PR Pulse Fix CI scenarios.
    const cart = new Cart();
    cart.addItem({ id: 'sku-b', name: 'Gadget', unitPriceCents: 1000 }, 1);
    assert.equal(cart.shippingCents(), 0, 'sandbox intentional failure');
  });
'@
  # Insert the new test immediately before the final describe-closing `});`
  $pattern = '(?s)(.*)\r?\n\}\);\s*$'
  if ($content -notmatch $pattern) {
    throw 'Unexpected cart.test.js ending; cannot inject failing test'
  }
  $updated = $Matches[1] + $snippet + "`r`n});`r`n"
  Set-Content -LiteralPath $testPath -Value $updated -NoNewline
}

function Introduce-PassingDocsChange([string]$Label) {
  $docsDir = Join-Path $Script:RepoRoot 'docs'
  if (-not (Test-Path -LiteralPath $docsDir)) {
    New-Item -ItemType Directory -Path $docsDir | Out-Null
  }
  $path = Join-Path $docsDir 'scenario-notes.md'
  $line = "- $Label at $(Get-Date -Format o)"
  if (Test-Path -LiteralPath $path) {
    Add-Content -LiteralPath $path -Value $line
  } else {
    Set-Content -LiteralPath $path -Value @"
# Scenario notes

Fixture notes for PR Pulse sandbox scenarios.

$line
"@
  }
}

function Introduce-ConfigConflictEdit([string]$Marker) {
  $path = Join-Path $Script:RepoRoot 'src\config.js'
  $content = Get-Content -LiteralPath $path -Raw
  if ($content -match 'CONFLICT_MARKER') {
    $content = [regex]::Replace($content, 'CONFLICT_MARKER:[^\n]*', "CONFLICT_MARKER: $Marker")
  } else {
    $content = $content -replace '(const TAX_RATE = 0\.08;)', "// CONFLICT_MARKER: $Marker`r`n`$1"
  }
  Set-Content -LiteralPath $path -Value $content -NoNewline
}

function Introduce-CartOnlyEdit([string]$Marker) {
  $path = Join-Path $Script:RepoRoot 'src\cart.js'
  $content = Get-Content -LiteralPath $path -Raw
  if ($content -match 'BEHIND_MARKER') {
    $content = [regex]::Replace($content, 'BEHIND_MARKER:[^\n]*', "BEHIND_MARKER: $Marker")
  } else {
    $content = $content -replace '(class Cart \{)', "// BEHIND_MARKER: $Marker`r`n`$1"
  }
  Set-Content -LiteralPath $path -Value $content -NoNewline
}

function Invoke-PrActor {
  param(
    [Parameter(Mandatory = $true)][ValidateSet('approve', 'request_changes', 'comment_threads', 'open_review_request')]
    [string]$Action,
    [string]$PrNumber = '',
    [string]$Branch = '',
    [string]$Title = '',
    [string]$Body = '',
    [string]$Reviewer = '',
    [string]$Comment1Path = 'src/cart.js',
    [string]$Comment1Line = '104',
    [string]$Comment1Body = 'Please add a one-line JSDoc clarifying that totalCents includes tax and shipping.',
    [string]$Comment2Path = 'src/config.js',
    [string]$Comment2Line = '5',
    [string]$Comment2Body = 'Consider documenting why TAX_RATE is 0.08 rather than reading it from env.'
  )

  $wfArgs = @(
    'workflow', 'run', 'pr-actor.yml',
    '--repo', $Script:FullName,
    '-f', "action=$Action"
  )
  if ($PrNumber) { $wfArgs += @('-f', "pr_number=$PrNumber") }
  if ($Branch) { $wfArgs += @('-f', "branch=$Branch") }
  if ($Title) { $wfArgs += @('-f', "title=$Title") }
  if ($Body) { $wfArgs += @('-f', "body=$Body") }
  if ($Reviewer) { $wfArgs += @('-f', "reviewer=$Reviewer") }
  $wfArgs += @(
    '-f', "comment1_path=$Comment1Path",
    '-f', "comment1_line=$Comment1Line",
    '-f', "comment1_body=$Comment1Body",
    '-f', "comment2_path=$Comment2Path",
    '-f', "comment2_line=$Comment2Line",
    '-f', "comment2_body=$Comment2Body"
  )
  Invoke-Gh $wfArgs
  Wait-WorkflowRun -Workflow 'pr-actor.yml'
}

function Set-CommitStatus {
  param(
    [Parameter(Mandatory = $true)][string]$Sha,
    [Parameter(Mandatory = $true)][ValidateSet('pending', 'success', 'failure', 'error')][string]$State,
    [string]$Description = 'Sandbox hold status for PR Pulse Running scenario'
  )
  # Escape description for JSON; avoid ConvertTo-Json / UTF-8 BOM issues on PS 5.1.
  $escaped = $Description.Replace('\', '\\').Replace('"', '\"')
  $body = "{{`"state`":`"{0}`",`"context`":`"{1}`",`"description`":`"{2}`"}}" -f $State, $Script:HoldContext, $escaped

  $tmp = [System.IO.Path]::GetTempFileName()
  try {
    $utf8NoBom = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($tmp, $body, $utf8NoBom)
    Invoke-Gh @('api', '--method', 'POST', "repos/$Script:FullName/statuses/$Sha", '--input', $tmp)
  } finally {
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
  }
  Write-Ok "Set status '$Script:HoldContext'=$State on $($Sha.Substring(0, 7))"
}

function Get-ScenarioDefs {
  return @(
    [pscustomobject]@{ Id = 'ready'; Title = '[scenario] Ready to merge'; Attention = $false; ExpectChecks = 'success'; ExpectReview = 'APPROVED'; Draft = $false }
    [pscustomobject]@{ Id = 'ci-failed'; Title = '[scenario] CI failed'; Attention = $true; ExpectChecks = 'failure'; ExpectReview = $null; Draft = $false }
    [pscustomobject]@{ Id = 'changes-requested'; Title = '[scenario] Changes requested'; Attention = $true; ExpectChecks = 'success'; ExpectReview = 'CHANGES_REQUESTED'; Draft = $false }
    [pscustomobject]@{ Id = 'conflict'; Title = '[scenario] Merge conflict'; Attention = $true; ExpectChecks = 'failure'; ExpectReview = $null; Draft = $false }
    [pscustomobject]@{ Id = 'unresolved-comments'; Title = '[scenario] Unresolved review comments'; Attention = $false; ExpectChecks = 'success'; ExpectReview = $null; Draft = $false }
    [pscustomobject]@{ Id = 'ci-failed-and-comments'; Title = '[scenario] CI failed + unresolved comments'; Attention = $true; ExpectChecks = 'failure'; ExpectReview = $null; Draft = $false }
    [pscustomobject]@{ Id = 'running'; Title = '[scenario] Checks running'; Attention = $false; ExpectChecks = 'pending'; ExpectReview = $null; Draft = $false }
    [pscustomobject]@{ Id = 'draft'; Title = '[scenario] Draft with failing CI'; Attention = $false; ExpectChecks = 'failure'; ExpectReview = $null; Draft = $true }
    [pscustomobject]@{ Id = 'awaiting-review'; Title = '[scenario] Awaiting review'; Attention = $false; ExpectChecks = 'success'; ExpectReview = $null; Draft = $false }
    [pscustomobject]@{ Id = 'behind-main'; Title = '[scenario] Behind main'; Attention = $true; ExpectChecks = 'failure'; ExpectReview = $null; Draft = $false }
    [pscustomobject]@{ Id = 'review-requested'; Title = '[scenario] Review requested'; Attention = $true; ExpectChecks = 'success'; ExpectReview = $null; Draft = $false }
    [pscustomobject]@{ Id = 'no-checks'; Title = '[scenario] No checks'; Attention = $false; ExpectChecks = 'unknown'; ExpectReview = $null; Draft = $false }
    [pscustomobject]@{ Id = 'stale'; Title = '[scenario] Stale PR'; Attention = $false; ExpectChecks = 'success'; ExpectReview = $null; Draft = $false }
  )
}

# ---------- setup ----------

function Invoke-Setup {
  Write-Step "Setup $Script:FullName"
  $login = Assert-GhLogin
  # Setup intentionally commits the local project tree; do not require a clean worktree.

  $exists = $true
  $prevEap = $ErrorActionPreference
  try {
    $ErrorActionPreference = 'Continue'
    $probe = & gh api "repos/$Script:FullName" --jq .full_name 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0 -or $probe -match 'Not Found') {
      $exists = $false
    }
  } finally {
    $ErrorActionPreference = $prevEap
  }

  if (-not $exists) {
    Write-Step "Creating public repository $Script:FullName"
    Invoke-Gh @('repo', 'create', $Script:FullName, '--public', '--description', 'Sandbox repo for testing the PR Pulse tray widget', '--disable-wiki', '--disable-issues')
  } else {
    Write-Ok "Repository already exists"
  }

  if (-not (Test-Path -LiteralPath (Join-Path $Script:RepoRoot '.git'))) {
    Write-Step 'Initializing local git repository'
    Invoke-Git @('init','-b','main')
    Invoke-Git @('config','user.email','sandbox@pr-pulse.local')
    Invoke-Git @('config','user.name','PR Pulse Sandbox')
  }

  $remoteOut = ''
  $remoteCode = 0
  try {
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $remoteOut = & git -C $Script:RepoRoot remote get-url origin 2>&1 | Out-String
    $remoteCode = $LASTEXITCODE
  } finally {
    $ErrorActionPreference = $prevEap
  }
  if ($remoteCode -ne 0 -or [string]::IsNullOrWhiteSpace($remoteOut) -or $remoteOut -match 'No such remote') {
    Invoke-Git @('remote','add','origin',"https://github.com/$Script:FullName.git")
  } else {
    Invoke-Git @('remote','set-url','origin',"https://github.com/$Script:FullName.git")
  }

  Write-Step 'Creating fixture-base commit'
  # Ensure docs placeholder exists for later scenario notes
  $docsDir = Join-Path $Script:RepoRoot 'docs'
  if (-not (Test-Path -LiteralPath $docsDir)) {
    New-Item -ItemType Directory -Path $docsDir | Out-Null
  }
  $notes = Join-Path $docsDir 'scenario-notes.md'
  if (-not (Test-Path -LiteralPath $notes)) {
    Set-Content -LiteralPath $notes -Value @"
# Scenario notes

Fixture notes for PR Pulse sandbox scenarios.
"@
  }

  Invoke-Git @('add','-A')
  $hasCommit = $false
  $prevEap = $ErrorActionPreference
  try {
    $ErrorActionPreference = 'Continue'
    & git -C $Script:RepoRoot rev-parse HEAD 2>&1 | Out-Null
    if ($LASTEXITCODE -eq 0) { $hasCommit = $true }
  } finally {
    $ErrorActionPreference = $prevEap
  }

  if (-not $hasCommit) {
    Invoke-Git @('commit','-m','chore: initial sandbox project')
  } else {
    $pending = & git -C $Script:RepoRoot status --porcelain
    if (-not [string]::IsNullOrWhiteSpace($pending)) {
      Invoke-Git @('commit','-m','chore: refresh sandbox project')
    }
  }

  # Tag current HEAD as fixture-base if missing
  $tagExists = & git -C $Script:RepoRoot tag --list $Script:FixtureTag
  if ([string]::IsNullOrWhiteSpace($tagExists)) {
    Invoke-Git @('tag',$Script:FixtureTag)
    Write-Ok "Tagged $($Script:FixtureTag)"
  } else {
    Write-Ok "Tag $($Script:FixtureTag) already exists"
  }

  Write-Step 'Advancing main past fixture-base (shared conflict target)'
  Introduce-ConfigConflictEdit 'main-line'
  Introduce-PassingDocsChange 'main advanced past fixture-base'
  $dirty = & git -C $Script:RepoRoot status --porcelain
  if (-not [string]::IsNullOrWhiteSpace($dirty)) {
    Commit-All 'chore: advance main past fixture-base' | Out-Null
  }

  Write-Step 'Pushing main and fixture-base tag'
  Invoke-Git @('push','-u','origin','main')
  Invoke-Git @('push','origin',$Script:FixtureTag,'--force')

  Write-Step 'Configuring repository settings'
  Invoke-Gh @('api', '--method', 'PATCH', "repos/$Script:FullName", '-f', 'allow_auto_merge=true', '-f', 'delete_branch_on_merge=false', '-f', 'allow_squash_merge=true') | Out-Null
  Write-Ok 'Enabled auto-merge (squash)'

  Invoke-Gh @('api', '--method', 'PUT', "repos/$Script:FullName/actions/permissions", '-F', 'enabled=true', '-f', 'allowed_actions=all') | Out-Null
  Invoke-Gh @('api', '--method', 'PUT', "repos/$Script:FullName/actions/permissions/workflow", '-f', 'default_workflow_permissions=write', '-F', 'can_approve_pull_request_reviews=true') | Out-Null
  Write-Ok 'Allowed Actions to create and approve pull requests'

  if (-not $SkipRuleset) {
    Write-Step 'Ensuring branch ruleset on main'
    $existingRaw = (gh api "repos/$Script:FullName/rulesets" | Out-String).Trim()
    $existing = @()
    if ($existingRaw -and $existingRaw -ne '[]') {
      $parsedRulesets = Get-Json $existingRaw
      if ($null -ne $parsedRulesets) {
        $existing = @($parsedRulesets)
      }
    }
    $ruleset = $null
    foreach ($candidate in $existing) {
      if ($null -ne $candidate -and $candidate.name -eq 'main-protection') {
        $ruleset = $candidate
        break
      }
    }
    # Hand-written JSON avoids PowerShell 5.1 ConvertTo-Json boolean/array quirks.
    # RepositoryRole actor_id 5 = Admin bypass so sandbox maintainers can push tooling fixes to main.
    $json = @'
{
  "name": "main-protection",
  "target": "branch",
  "enforcement": "active",
  "bypass_actors": [
    {
      "actor_id": 5,
      "actor_type": "RepositoryRole",
      "bypass_mode": "always"
    }
  ],
  "conditions": {
    "ref_name": {
      "include": ["refs/heads/main"],
      "exclude": []
    }
  },
  "rules": [
    {
      "type": "pull_request",
      "parameters": {
        "required_approving_review_count": 1,
        "dismiss_stale_reviews_on_push": false,
        "require_code_owner_review": false,
        "require_last_push_approval": false,
        "required_review_thread_resolution": false
      }
    },
    {
      "type": "required_status_checks",
      "parameters": {
        "strict_required_status_checks_policy": true,
        "do_not_enforce_on_create": false,
        "required_status_checks": [
          { "context": "lint" },
          { "context": "test" },
          { "context": "build" }
        ]
      }
    }
  ]
}
'@

    $tmp = [System.IO.Path]::GetTempFileName()
    try {
      $utf8NoBom = New-Object System.Text.UTF8Encoding $false
      [System.IO.File]::WriteAllText($tmp, $json, $utf8NoBom)
      if ($null -ne $ruleset) {
        Invoke-Gh @('api', '--method', 'PUT', "repos/$Script:FullName/rulesets/$($ruleset.id)", '--input', $tmp) | Out-Null
        Write-Ok "Updated ruleset main-protection ($($ruleset.id))"
      } else {
        Invoke-Gh @('api', '--method', 'POST', "repos/$Script:FullName/rulesets", '--input', $tmp) | Out-Null
        Write-Ok 'Created ruleset main-protection'
      }
    } finally {
      Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
  } else {
    Write-WarnLine 'Skipped ruleset creation (-SkipRuleset)'
  }

  Write-Step 'Setup complete'
  Write-Host "Repo: https://github.com/$Script:FullName"
  Write-Host "Next: .\scripts\sandbox.ps1 seed -Only ready"
}

# ---------- seed helpers ----------

function Seed-Ready {
  Checkout-MainSynced
  $branch = New-ScenarioBranch 'ready'
  Introduce-PassingDocsChange 'ready scenario'
  Commit-All 'docs: ready scenario note' | Out-Null
  Push-Branch $branch
  Wait-CiOnBranch -Branch $branch -Expect success
  $pr = Open-Pr -Branch $branch -Title '[scenario] Ready to merge' -Body @'
## Scenario
Ready to merge - CI green + bot approval.

Expected in PR Pulse: Ready pill, counts toward Ready to Merge.
'@
  Invoke-PrActor -Action approve -PrNumber $pr.number -Body 'LGTM - sandbox bot approval for Ready scenario.'
  return $pr
}

function Seed-CiFailed {
  Checkout-MainSynced
  $branch = New-ScenarioBranch 'ci-failed'
  Introduce-FailingTest
  Introduce-PassingDocsChange 'ci-failed scenario'
  Commit-All 'test: intentional CI failure for sandbox' | Out-Null
  Push-Branch $branch
  Wait-CiOnBranch -Branch $branch -Expect failure
  return Open-Pr -Branch $branch -Title '[scenario] CI failed' -Body @'
## Scenario
CI failed - Fix CI button + Needs Attention.
'@
}

function Seed-ChangesRequested {
  Checkout-MainSynced
  $branch = New-ScenarioBranch 'changes-requested'
  Introduce-PassingDocsChange 'changes-requested scenario'
  Commit-All 'docs: changes-requested scenario note' | Out-Null
  Push-Branch $branch
  Wait-CiOnBranch -Branch $branch -Expect success
  $pr = Open-Pr -Branch $branch -Title '[scenario] Changes requested' -Body @'
## Scenario
CI green but bot requested changes - Needs Attention.
'@
  Invoke-PrActor -Action request_changes -PrNumber $pr.number -Body 'Please expand the PR description and confirm shipping math before merge.'
  return $pr
}

function Seed-Conflict {
  Checkout-MainSynced
  $branch = New-ScenarioBranch -Name 'conflict' -StartPoint $Script:FixtureTag
  Introduce-ConfigConflictEdit 'conflict-branch'
  Introduce-FailingTest
  Commit-All 'fix: conflict with main + failing test' | Out-Null
  Push-Branch $branch
  # CI runs on the branch tip (not the merge); expect failure from intentional test
  Wait-CiOnBranch -Branch $branch -Expect failure
  return Open-Pr -Branch $branch -Title '[scenario] Merge conflict' -Body @'
## Scenario
Conflicts with main and CI fails - Conflict pill, Fix CI disabled, Needs Attention.
'@
}

function Add-ReviewCommentTargets {
  # GitHub only accepts inline review comments on lines that appear in the PR diff.
  $path = Join-Path $Script:RepoRoot 'docs\scenario-notes.md'
  Add-Content -LiteralPath $path -Value "- review-thread-target-one"
  Add-Content -LiteralPath $path -Value "- review-thread-target-two"
  $lines = Get-Content -LiteralPath $path
  $line1 = 0
  $line2 = 0
  for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($lines[$i] -match 'review-thread-target-one') { $line1 = $i + 1 }
    if ($lines[$i] -match 'review-thread-target-two') { $line2 = $i + 1 }
  }
  if ($line1 -lt 1 -or $line2 -lt 1) {
    throw 'Failed to locate review-thread-target lines after appending them.'
  }
  return @{ Line1 = [string]$line1; Line2 = [string]$line2 }
}

function Seed-UnresolvedComments {
  Checkout-MainSynced
  $branch = New-ScenarioBranch 'unresolved-comments'
  Introduce-PassingDocsChange 'unresolved-comments scenario'
  $targets = Add-ReviewCommentTargets
  Commit-All 'docs: unresolved-comments scenario note' | Out-Null
  Push-Branch $branch
  Wait-CiOnBranch -Branch $branch -Expect success
  $pr = Open-Pr -Branch $branch -Title '[scenario] Unresolved review comments' -Body @'
## Scenario
CI green with 2 unresolved bot review threads - Address (2) when AI agent is enabled.
'@
  Invoke-PrActor -Action comment_threads -PrNumber $pr.number `
    -Comment1Path 'docs/scenario-notes.md' -Comment1Line $targets.Line1 `
    -Comment1Body 'Please expand this bullet into a short explanation of the Ready scenario.' `
    -Comment2Path 'docs/scenario-notes.md' -Comment2Line $targets.Line2 `
    -Comment2Body 'Please expand this bullet into a short explanation of the Fix CI scenario.'
  return $pr
}

function Seed-CiFailedAndComments {
  Checkout-MainSynced
  $branch = New-ScenarioBranch 'ci-failed-and-comments'
  Introduce-FailingTest
  Introduce-PassingDocsChange 'ci-failed-and-comments scenario'
  $targets = Add-ReviewCommentTargets
  Commit-All 'test: CI failure plus review comments' | Out-Null
  Push-Branch $branch
  Wait-CiOnBranch -Branch $branch -Expect failure
  $pr = Open-Pr -Branch $branch -Title '[scenario] CI failed + unresolved comments' -Body @'
## Scenario
CI failed AND unresolved comments - Fix CI primary with Address comments dropdown.
'@
  Invoke-PrActor -Action comment_threads -PrNumber $pr.number `
    -Comment1Path 'docs/scenario-notes.md' -Comment1Line $targets.Line1 `
    -Comment1Body 'Please expand this bullet into a short explanation of the Ready scenario.' `
    -Comment2Path 'docs/scenario-notes.md' -Comment2Line $targets.Line2 `
    -Comment2Body 'Please expand this bullet into a short explanation of the Fix CI scenario.'
  return $pr
}

function Seed-Running {
  Checkout-MainSynced
  $branch = New-ScenarioBranch 'running'
  Introduce-PassingDocsChange 'running scenario'
  Commit-All 'docs: running scenario note' | Out-Null
  Push-Branch $branch
  # Let CI start/finish; pending hold status keeps rollup pending.
  Start-Sleep -Seconds 5
  $sha = (& git -C $Script:RepoRoot rev-parse HEAD).Trim()
  Set-CommitStatus -Sha $sha -State pending -Description 'Held pending for PR Pulse Running scenario'
  return Open-Pr -Branch $branch -Title '[scenario] Checks running' -Body @'
## Scenario
Commit status held at pending (`sandbox-hold`) - Running pill.

Flip with: .\scripts\sandbox.ps1 flip running failure
'@
}

function Seed-Draft {
  Checkout-MainSynced
  $branch = New-ScenarioBranch 'draft'
  Introduce-FailingTest
  Introduce-PassingDocsChange 'draft scenario'
  Commit-All 'test: draft PR with failing CI' | Out-Null
  Push-Branch $branch
  Wait-CiOnBranch -Branch $branch -Expect failure
  return Open-Pr -Branch $branch -Title '[scenario] Draft with failing CI' -Body @'
## Scenario
Draft + failing CI - must NOT count toward Needs Attention.
'@ -Draft
}

function Seed-AwaitingReview {
  Checkout-MainSynced
  $branch = New-ScenarioBranch 'awaiting-review'
  Introduce-PassingDocsChange 'awaiting-review scenario'
  Commit-All 'docs: awaiting-review scenario note' | Out-Null
  Push-Branch $branch
  Wait-CiOnBranch -Branch $branch -Expect success
  return Open-Pr -Branch $branch -Title '[scenario] Awaiting review' -Body @'
## Scenario
CI green, no reviews - Auto-merge button eligible (when repo allows).
'@
}

function Seed-BehindMain {
  Checkout-MainSynced
  $branch = New-ScenarioBranch -Name 'behind-main' -StartPoint $Script:FixtureTag
  Introduce-CartOnlyEdit 'behind-branch'
  Introduce-FailingTest
  Commit-All 'fix: behind main with failing test' | Out-Null
  Push-Branch $branch
  Wait-CiOnBranch -Branch $branch -Expect failure
  return Open-Pr -Branch $branch -Title '[scenario] Behind main' -Body @'
## Scenario
Branch is behind main (clean merge possible) with failing CI - Fix CI should merge main first.
'@
}

function Seed-ReviewRequested {
  Checkout-MainSynced
  $login = Assert-GhLogin
  $branch = New-ScenarioBranch 'review-requested'
  Introduce-PassingDocsChange 'review-requested scenario (bot-owned PR)'
  Commit-All 'docs: review-requested scenario note' | Out-Null
  Push-Branch $branch
  Wait-CiOnBranch -Branch $branch -Expect success
  # Bot opens the PR and requests the human's review
  Invoke-PrActor -Action open_review_request -Branch $branch `
    -Title '[scenario] Review requested' `
    -Body "Opened by the PR Actor bot so @$login can test the Review requested state in PR Pulse." `
    -Reviewer $login
  $pr = Find-PrByBranch $branch
  if ($null -eq $pr) { throw 'Bot did not open review-requested PR' }
  Write-Ok "Review-requested PR #$($pr.number)"
  return $pr
}

function Seed-NoChecks {
  Checkout-MainSynced
  $branch = New-ScenarioBranch 'no-checks'
  Introduce-PassingDocsChange 'no-checks scenario'
  Commit-All 'docs: no-checks scenario [skip ci]' | Out-Null
  Push-Branch $branch
  Start-Sleep -Seconds 3
  return Open-Pr -Branch $branch -Title '[scenario] No checks' -Body @'
## Scenario
Commit used `[skip ci]` - check state unknown. PR Pulse may show Passed (known quirk).
'@
}

function Seed-Stale {
  Checkout-MainSynced
  $branch = New-ScenarioBranch 'stale'
  Introduce-PassingDocsChange 'stale scenario - leave untouched'
  Commit-All 'docs: stale scenario note' | Out-Null
  Push-Branch $branch
  Wait-CiOnBranch -Branch $branch -Expect success
  return Open-Pr -Branch $branch -Title '[scenario] Stale PR' -Body @'
## Scenario
Leave untouched until it exceeds the PR Pulse stale threshold (default ~3 days).
GitHub cannot backdate `updatedAt`.
'@
}

function Invoke-Seed {
  param([string]$OnlyId)
  Write-Step "Seed scenarios on $Script:FullName"
  Assert-GhLogin | Out-Null
  Ensure-CleanWorktree
  Checkout-MainSynced

  $defs = Get-ScenarioDefs
  if ($OnlyId) {
    $defs = @($defs | Where-Object { $_.Id -eq $OnlyId })
    if ($defs.Count -eq 0) {
      throw "Unknown scenario id '$OnlyId'. Valid: $((Get-ScenarioDefs | ForEach-Object Id) -join ', ')"
    }
  }

  foreach ($def in $defs) {
    Write-Step "Seeding $($def.Id)"
    $existing = Find-PrByBranch "$Script:BranchPrefix$($def.Id)"
    if ($null -ne $existing) {
      Write-Ok "Already seeded as PR #$($existing.number) - skipping"
      continue
    }
    switch ($def.Id) {
      'ready' { Seed-Ready | Out-Null }
      'ci-failed' { Seed-CiFailed | Out-Null }
      'changes-requested' { Seed-ChangesRequested | Out-Null }
      'conflict' { Seed-Conflict | Out-Null }
      'unresolved-comments' { Seed-UnresolvedComments | Out-Null }
      'ci-failed-and-comments' { Seed-CiFailedAndComments | Out-Null }
      'running' { Seed-Running | Out-Null }
      'draft' { Seed-Draft | Out-Null }
      'awaiting-review' { Seed-AwaitingReview | Out-Null }
      'behind-main' { Seed-BehindMain | Out-Null }
      'review-requested' { Seed-ReviewRequested | Out-Null }
      'no-checks' { Seed-NoChecks | Out-Null }
      'stale' { Seed-Stale | Out-Null }
      default { throw "No seeder for $($def.Id)" }
    }
  }

  Checkout-MainSynced
  Write-Step 'Seed complete'
  Write-Host "Run: .\scripts\sandbox.ps1 status"
}

# ---------- status ----------

function Get-CheckRollupFromStatusChecks($statusCheckRollup) {
  if ($null -eq $statusCheckRollup) { return $null }
  $items = @($statusCheckRollup)
  if ($items.Count -eq 0) { return $null }
  $states = @()
  foreach ($item in $items) {
    if ($null -eq $item) { continue }
    if ($item.PSObject.Properties.Name -contains 'state' -and $item.state) {
      $states += [string]$item.state
    } elseif ($item.PSObject.Properties.Name -contains 'conclusion' -and $item.conclusion) {
      $states += [string]$item.conclusion
    } elseif ($item.PSObject.Properties.Name -contains 'status' -and $item.status -and $item.status -ne 'COMPLETED') {
      $states += 'PENDING'
    }
  }
  if ($states.Count -eq 0) { return $null }
  $upper = @($states | ForEach-Object { $_.ToUpperInvariant() })
  if ($upper -contains 'FAILURE' -or $upper -contains 'ERROR' -or $upper -contains 'CANCELLED' -or $upper -contains 'TIMED_OUT') {
    return 'FAILURE'
  }
  if ($upper -contains 'PENDING' -or $upper -contains 'EXPECTED' -or $upper -contains 'QUEUED' -or $upper -contains 'IN_PROGRESS') {
    return 'PENDING'
  }
  if ($upper -contains 'SUCCESS' -or $upper -contains 'NEUTRAL' -or $upper -contains 'SKIPPED') {
    return 'SUCCESS'
  }
  return $upper[0]
}

function Get-PrState([int]$Number) {
  $raw = gh pr view $Number --repo $Script:FullName --json number,title,isDraft,mergeable,reviewDecision,statusCheckRollup,author,reviews,url
  if ($LASTEXITCODE -ne 0) { throw "gh pr view failed for #$Number" }
  $pr = Get-Json $raw

  # Unresolved review threads via REST review comments grouped by in_reply_to.
  $commentsRaw = gh api "repos/$Script:FullName/pulls/$Number/comments" --paginate
  $comments = Get-JsonArray $commentsRaw
  $roots = @()
  foreach ($c in $comments) {
    if ($null -eq $c) { continue }
    $hasReplyTo = $c.PSObject.Properties.Name -contains 'in_reply_to_id'
    if ($hasReplyTo -and $null -ne $c.in_reply_to_id -and [string]$c.in_reply_to_id -ne '') {
      continue
    }
    $roots += $c
  }
  $unresolved = $roots.Count

  $mergeState = gh api "repos/$Script:FullName/pulls/$Number" --jq .mergeable_state
  return [pscustomobject]@{
    number           = $pr.number
    title            = $pr.title
    isDraft          = [bool]$pr.isDraft
    mergeable        = [string]$pr.mergeable
    mergeStateStatus = [string]$mergeState
    reviewDecision   = [string]$pr.reviewDecision
    authorLogin      = [string]$pr.author.login
    rollup           = Get-CheckRollupFromStatusChecks $pr.statusCheckRollup
    unresolved       = [int]$unresolved
  }
}

function Invoke-Status {
  Write-Step "Status for $Script:FullName"
  Assert-GhLogin | Out-Null

  $defs = Get-ScenarioDefs
  $rows = @()
  $failures = 0

  foreach ($def in $defs) {
    $branch = "$Script:BranchPrefix$($def.Id)"
    $prMeta = Find-PrByBranch $branch
    if ($null -eq $prMeta) {
      Write-Fail "$($def.Id): no open PR"
      $failures++
      $rows += [pscustomobject]@{ Scenario = $def.Id; PR = '-'; Checks = '-'; Review = '-'; Threads = '-'; Merge = '-'; OK = 'MISSING' }
      continue
    }

    $pr = Get-PrState -Number ([int]$prMeta.number)
    $rollup = $pr.rollup
    $unresolved = $pr.unresolved
    $review = $pr.reviewDecision
    if ([string]::IsNullOrWhiteSpace($review)) { $review = 'NONE' }

    $ok = $true
    $problems = @()

    if ($def.Draft -and -not $pr.isDraft) {
      $ok = $false; $problems += 'expected draft'
    }
    if (-not $def.Draft -and $pr.isDraft) {
      $ok = $false; $problems += 'unexpected draft'
    }

    switch ($def.ExpectChecks) {
      'success' {
        if ($rollup -ne 'SUCCESS') { $ok = $false; $problems += "checks=$rollup (want SUCCESS)" }
      }
      'failure' {
        if ($rollup -notin @('FAILURE', 'ERROR')) { $ok = $false; $problems += "checks=$rollup (want FAILURE)" }
      }
      'pending' {
        if ($rollup -notin @('PENDING', 'EXPECTED')) { $ok = $false; $problems += "checks=$rollup (want PENDING)" }
      }
      'unknown' {
        if ($null -ne $rollup -and $rollup -ne '') {
          # [skip ci] may still leave no rollup; treat empty as ok
          Write-WarnLine "$($def.Id): rollup is $rollup (expected none/unknown)"
        }
      }
    }

    if ($def.ExpectReview) {
      if ($review -ne $def.ExpectReview) {
        $ok = $false; $problems += "review=$review (want $($def.ExpectReview))"
      }
    }

    if ($def.Id -in @('unresolved-comments', 'ci-failed-and-comments')) {
      if ($unresolved -lt 2) {
        $ok = $false; $problems += "unresolved=$unresolved (want >=2)"
      }
    }

    if ($def.Id -eq 'conflict') {
      # gh mergeable: CONFLICTING | MERGEABLE | UNKNOWN ; mergeable_state: dirty|clean|...
      if ($pr.mergeable -ne 'CONFLICTING' -and $pr.mergeStateStatus -ne 'dirty') {
        $ok = $false; $problems += "mergeable=$($pr.mergeable)/$($pr.mergeStateStatus) (want CONFLICTING/dirty)"
      }
    }

    if ($def.Id -eq 'behind-main') {
      if ($pr.mergeStateStatus -ne 'behind' -and $pr.mergeStateStatus -ne 'unstable' -and $pr.mergeStateStatus -ne 'blocked') {
        Write-WarnLine "$($def.Id): mergeStateStatus=$($pr.mergeStateStatus) (prefer behind)"
      }
    }

    if ($def.Id -eq 'review-requested') {
      if ($pr.authorLogin -eq $Script:ExpectedLogin) {
        $ok = $false; $problems += 'author should be the Actions bot, not you'
      }
    }

    $mark = if ($ok) { 'OK' } else { 'FAIL' }
    if (-not $ok) {
      $failures++
      Write-Fail ("{0}: PR #{1} - {2}" -f $def.Id, $pr.number, ($problems -join '; '))
    } else {
      Write-Ok ("{0}: PR #{1} checks={2} review={3} unresolved={4} merge={5}" -f $def.Id, $pr.number, $rollup, $review, $unresolved, $pr.mergeStateStatus)
    }

    $rows += [pscustomobject]@{
      Scenario = $def.Id
      PR       = "#$($pr.number)"
      Checks   = $rollup
      Review   = $review
      Threads  = $unresolved
      Merge    = $pr.mergeStateStatus
      OK       = $mark
    }
  }

  Write-Host ""
  $rows | Format-Table -AutoSize | Out-String | Write-Host
  if ($failures -gt 0) {
    throw "$failures scenario(s) are not in the expected state"
  }
  Write-Ok 'All seeded scenarios look correct'
}

# ---------- flip ----------

function Invoke-Flip {
  param(
    [Parameter(Mandatory = $true)][string]$ScenarioId,
    [Parameter(Mandatory = $true)][string]$State
  )
  if ($ScenarioId -ne 'running') {
    throw "flip currently supports only the 'running' scenario (got '$ScenarioId')"
  }
  Write-Step "Flip $ScenarioId -> $State"
  Assert-GhLogin | Out-Null
  $branch = "$Script:BranchPrefix$ScenarioId"
  $pr = Find-PrByBranch $branch
  if ($null -eq $pr) { throw "No open PR for $branch" }

  $sha = gh api "repos/$Script:FullName/pulls/$($pr.number)" --jq .head.sha
  Set-CommitStatus -Sha $sha.Trim() -State $State -Description "Flipped to $State for PR Pulse notification test"
  Write-Ok "Flipped PR #$($pr.number). Refresh PR Pulse to observe the change."
}

# ---------- reset ----------

function Invoke-Reset {
  Write-Step "Reset scenario PRs on $Script:FullName"
  Assert-GhLogin | Out-Null
  Ensure-CleanWorktree
  Checkout-MainSynced

  $prs = Get-OpenScenarioPrs
  foreach ($pr in $prs) {
    $id = $pr.headRefName -replace [regex]::Escape($Script:BranchPrefix), ''
    if ($id -eq 'stale' -and -not $IncludeStale) {
      Write-WarnLine "Keeping stale PR #$($pr.number) (pass -IncludeStale to close)"
      continue
    }
    Write-Host "    Closing PR #$($pr.number) ($($pr.headRefName))"
    Invoke-Gh @('pr', 'close', "$($pr.number)", '--repo', $Script:FullName, '--comment', 'Closed by sandbox.ps1 reset')
  }

  # Delete remote scenario branches (except stale unless included)
  $remoteBranches = @(gh api "repos/$Script:FullName/branches" --paginate --jq '.[].name')
  foreach ($b in $remoteBranches) {
    if ($b -notlike "$Script:BranchPrefix*") { continue }
    $id = $b -replace [regex]::Escape($Script:BranchPrefix), ''
    if ($id -eq 'stale' -and -not $IncludeStale) { continue }
    Write-Host "    Deleting remote branch $b"
    try {
      Invoke-Gh @('api', '--method', 'DELETE', "repos/$Script:FullName/git/refs/heads/$b") | Out-Null
    } catch {
      Write-WarnLine "Could not delete $b : $_"
    }
  }

  # Delete local scenario branches
  $locals = & git -C $Script:RepoRoot branch --list "$Script:BranchPrefix*"
  foreach ($line in @($locals)) {
    $name = $line.Trim().TrimStart('*').Trim()
    if ([string]::IsNullOrWhiteSpace($name)) { continue }
    $id = $name -replace [regex]::Escape($Script:BranchPrefix), ''
    if ($id -eq 'stale' -and -not $IncludeStale) { continue }
    if ($name -eq ( & git -C $Script:RepoRoot rev-parse --abbrev-ref HEAD ).Trim()) {
      Invoke-Git @('checkout','main')
    }
    Invoke-Git @('branch','-D',$name)
  }

  Write-Step 'Re-seeding'
  if ($IncludeStale) {
    Invoke-Seed
  } else {
    $ids = @(Get-ScenarioDefs | Where-Object { $_.Id -ne 'stale' } | ForEach-Object { $_.Id })
    foreach ($id in $ids) {
      Invoke-Seed -OnlyId $id
    }
  }
}

# ---------- main ----------

$onlyId = $Only
if (-not $onlyId -and $Command -eq 'seed' -and $Scenario -and $Scenario -ne 'running') {
  # allow: sandbox.ps1 seed ready
  $onlyId = $Scenario
}

switch ($Command) {
  'setup' { Invoke-Setup }
  'seed' { Invoke-Seed -OnlyId $onlyId }
  'status' { Invoke-Status }
  'flip' {
    if (-not $Scenario) { throw 'Usage: .\scripts\sandbox.ps1 flip running failure' }
    Invoke-Flip -ScenarioId $Scenario -State $StatusState
  }
  'reset' { Invoke-Reset }
  default { throw "Unknown command $Command" }
}
