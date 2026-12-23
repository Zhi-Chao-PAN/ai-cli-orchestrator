[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$launcher = Join-Path $repo 'bin/aiw.ps1'
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('aiw-plan-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($tempRoot)
$policyPath = Join-Path $tempRoot 'policy.json'
$marker = Join-Path $tempRoot 'started'
$script:checks = 0

function Assert-Plan {
    param([bool]$Condition, [string]$Description)
    if (-not $Condition) { throw $Description }
    $script:checks++
}

function Invoke-Checked {
    param([scriptblock]$Call, [int]$Expected = 0)
    $text = @(& $Call) -join [Environment]::NewLine
    $code = $LASTEXITCODE
    $envelope = $text | ConvertFrom-Json
    Assert-Plan ($code -eq $Expected -and $envelope.exitCode -eq $Expected) "Unexpected exit for $Call"
    Assert-Plan ($envelope.schemaVersion -eq 2 -and $envelope.productVersion) 'Missing version'
    Assert-Plan ($text -notmatch 'never-print|aiw-plan-|environmentOverlay|standardInputText|filePath|arguments|promptText|private-dir') 'Private binding leaked'
    return $envelope
}

function Save-Policy {
    [IO.File]::WriteAllText($policyPath, (ConvertTo-Json -InputObject $policy -Depth 12))
}

$previous = @{}
try {
    # Dot sourcing the legacy facade initializes its inventory. Direct all
    # probes at empty fixture locations, even on a configured developer host.
    foreach ($name in @('USERPROFILE','APPDATA','LOCALAPPDATA','AIW_CONFIG_PATH',
        'AIW_ARK_PATH','AIW_AGENT_PATH','AIW_MINIMAX_PATH','AIW_GOOGLE_PATH')) {
        $previous[$name] = [Environment]::GetEnvironmentVariable($name)
        $value = if ($name -eq 'AIW_CONFIG_PATH') { $null }
            elseif ($name -like 'AIW_*') { Join-Path $tempRoot 'absent.ps1' }
            else { $tempRoot }
        [Environment]::SetEnvironmentVariable($name, $value)
    }
    . (Join-Path $repo 'ai-workers.ps1')

    $primary = @'
[void][Console]::In.ReadToEnd()
[IO.File]::WriteAllText((Join-Path $PSScriptRoot 'started'), 'first')
[IO.File]::WriteAllText((Join-Path $PSScriptRoot 'policy.json'), '{}')
[Console]::Error.Write('never-print')
exit 7
'@
    $backup = @'
[Console]::Write('["recovered"]')
'@
    [IO.File]::WriteAllText((Join-Path $tempRoot 'claude.ps1'), $primary)
    [IO.File]::WriteAllText((Join-Path $tempRoot 'agy.ps1'), $backup)
    [IO.File]::WriteAllText((Join-Path $tempRoot 'mmx.ps1'), "throw 'unexpected launcher'")
    [void][IO.Directory]::CreateDirectory((Join-Path $tempRoot 'private-dir'))
    $policy = [ordered]@{
        schemaVersion = 2
        defaultRoute = 'review'
        workers = [ordered]@{
            text = @{adapter = 'minimax-cli/v1'; path = 'mmx.ps1'; model = 'fixture'; settings = @{region = 'cn'}}
            offline = @{adapter = 'claude-code/v1'; path = 'claude.ps1'; enabled = $false}
            first = @{adapter = 'claude-code/v1'; path = 'claude.ps1'; settings = @{configDirectory = 'private-dir'}}
            missing = @{adapter = 'claude-code/v1'; path = 'absent/claude.ps1'}
            second = @{adapter = 'antigravity/v1'; path = 'agy.ps1'}
        }
        profiles = @{
            pair = @{
                workers = @('text', 'offline', 'first', 'missing', 'second')
                fallback = @{maxAttempts = 3; on = @('process_exit','timeout')}
            }
        }
        routes = @{review = @{profile = 'pair'; requiredCapabilities = @('workspace.read')}}
    }
    Save-Policy
    $originalPolicy = [IO.File]::ReadAllText($policyPath)
    $preview = Invoke-Checked { & $launcher plan -ConfigPath $policyPath -Json }
    Assert-Plan ($preview.command -eq 'plan' -and $preview.ok -and $preview.attempts.Count -eq 0) 'Unexpected plan shape'
    Assert-Plan ($preview.resolvedRoute -eq 'review' -and $preview.selection.worker -eq 'first' -and $preview.selection.resolvedProfile -eq 'pair') 'Default route failed'
    Assert-Plan (($preview.candidates.worker -join ',') -eq 'first,second') 'Candidate order changed'
    Assert-Plan (($preview.candidates.promptTransport -join ',') -eq 'stdin,ephemeral-file') 'Transport preview mismatch'
    Assert-Plan (($preview.skipped.reason -join ',') -eq 'capability_denied,disabled,executable_not_found') 'Static audit mismatch'
    Assert-Plan ($preview.skipped[0].missingCapabilities[0] -eq 'workspace.read') 'Capability evidence missing'
    Assert-Plan ($preview.fallback.maxAttempts -eq 2 -and $preview.fallback.stopReason -eq 'exhausted') 'Effective attempts mismatch'
    Assert-Plan ($preview.planId -cmatch '^[a-f0-9]{64}$') 'Plan identifier missing'
    $again = Invoke-Checked { & $launcher plan -ConfigPath $policyPath -Json }
    Assert-Plan ($again.planId -ceq $preview.planId) 'Stable input changed identifier'
    $summary = (& $launcher plan -ConfigPath $policyPath | Out-String)
    Assert-Plan ($summary.Contains($preview.planId) -and $summary.Contains('first') -and $summary.Contains('second')) 'Human preview incomplete'
    Push-Location -LiteralPath $tempRoot
    try {
        $other = Invoke-Checked { & $launcher plan -ConfigPath policy.json -Json }
        Assert-Plan ($other.planId -cne $preview.planId) 'Workspace was omitted from plan identity'
    } finally {
        Pop-Location
    }
    $single = Invoke-Checked { & $launcher plan -ConfigPath $policyPath -NoFallback -Json }
    Assert-Plan ($single.fallback.stopReason -eq 'no_fallback' -and $single.candidates.Count -eq 1 -and $single.fallback.on.Count -eq 0) 'NoFallback preview widened'
    $write = Invoke-Checked { & $launcher plan -ConfigPath $policyPath -Profile pair -Mode write -Json }
    Assert-Plan ($write.fallback.stopReason -eq 'write_mode' -and $write.candidates.Count -eq 1) 'Write preview widened'
    Assert-Plan ($write.request.requiredCapabilities -contains 'workspace.write') 'Write capability omitted'
    $direct = Invoke-Checked { & $launcher plan -ConfigPath $policyPath -Worker text -Json }
    Assert-Plan ($direct.fallback.stopReason -eq 'direct_worker' -and $direct.selection.worker -eq 'text') 'Direct worker changed'
    $narrow = Invoke-Checked { & $launcher plan -ConfigPath $policyPath -RequireCapability context.long -Json }
    Assert-Plan ($narrow.selection.worker -eq 'second') 'Caller capability did not narrow selection'
    $fail = Invoke-Checked { & $launcher plan -ConfigPath $policyPath -Mode write -Json } 2
    Assert-Plan ($fail.command -eq 'plan' -and $fail.error.code -eq 'POLICY_DENIED') 'Route allowed implicit write'
    $fail = Invoke-Checked { & $launcher plan -Worker text -Route review -ConfigPath $policyPath -Json } 2
    Assert-Plan ($fail.error.code -eq 'SELECTION_REQUIRED') 'Conflicting selectors accepted'
    $fail = Invoke-Checked { & $launcher plan -ConfigPath $policyPath -PromptFile never-print -Json } 2
    Assert-Plan ($fail.error.code -eq 'PLAN_PROMPT_FORBIDDEN') 'Plan tried to read a work order'
    $fail = Invoke-Checked { & $launcher plan -ConfigPath $policyPath -Model never-print -Json } 2
    Assert-Plan ($fail.error.code -eq 'MODEL_OVERRIDE_FORBIDDEN') 'Model override accepted'
    $fail = Invoke-Checked { & $launcher run -ConfigPath $policyPath -NoFallback -ExpectedPlanId $preview.planId -Prompt never-print -Json } 2
    Assert-Plan ($fail.error.code -eq 'PLAN_CHANGED' -and $fail.attempts.Count -eq 0) 'Stale policy started a worker'
    $policy.workers.second.model = 'changed'
    Save-Policy
    $fail = Invoke-Checked { & $launcher run -ConfigPath $policyPath -ExpectedPlanId $preview.planId -Prompt never-print -Json } 2
    Assert-Plan ($fail.error.code -eq 'PLAN_CHANGED' -and $fail.attempts.Count -eq 0) 'Backup drift was ignored'
    $policy.workers.second.Remove('model')
    $policy.workers.first.settings.configDirectory = 'unavailable'
    Save-Policy
    $fail = Invoke-Checked { & $launcher plan -ConfigPath $policyPath -Json } 2
    Assert-Plan ($fail.error.code -eq 'PROFILE_DIRECTORY_INVALID') 'Profile failure fell through'
    $policy.workers.first.settings.configDirectory = 'private-dir'
    $policy.workers.missing.path = 'claude.ps1'
    $policy.workers.missing.settings = @{configDirectory = 'unavailable'}
    Save-Policy
    $blocked = Invoke-Checked { & $launcher plan -ConfigPath $policyPath -Json }
    Assert-Plan ($blocked.candidates.Count -eq 1 -and $blocked.fallback.blockedBy -eq 'PROFILE_DIRECTORY_INVALID') 'Blocked backup was bypassed'
    $policy.profiles.pair.fallback.on = @()
    Save-Policy
    $empty = Invoke-Checked { & $launcher plan -ConfigPath $policyPath -Json }
    Assert-Plan ($empty.candidates.Count -eq 1 -and $empty.fallback.stopReason -eq 'no_failure_kinds') 'Empty allowlist widened'
    [IO.File]::WriteAllText($policyPath, '{"schemaVersion":1}')
    $legacy = Invoke-Checked { & $launcher plan -ConfigPath $policyPath -Json } 2
    Assert-Plan ($legacy.error.code -eq 'CONFIG_MIGRATION_REQUIRED') 'Legacy config was implicitly migrated'
    [IO.File]::WriteAllText($policyPath, $originalPolicy)
    Assert-Plan (-not (Test-Path -LiteralPath $marker)) 'A preview or failed preflight started a child'
    Write-Output 'PASS offline selection, bounded fallback, private projection and drift guard'

    # Exercise the exact serialization boundary before testing process launch.
    # A successful recovery must retain both the outer and inner array shapes.
    foreach ($sample in @('[]', '["recovered"]', '[null]', '[[1]]', '[1,2]', '[{"id":1}]')) {
        $wireResult = [pscustomobject]@{output = (New-AiwRunOutputField -Text $sample).value}
        Assert-Plan ($wireResult.output -is [array]) "Decoder lost array shape for fixture $sample"
        $wire = ConvertTo-Json -InputObject $wireResult -Depth 20 -Compress
        Assert-Plan ($wire -ceq ('{"output":' + $sample + '}')) "Serialized array shape changed for fixture $sample"
        $readBack = ConvertFrom-Json -InputObject $wire
        Assert-Plan ($readBack.output -is [array]) "Envelope parsing lost array shape for fixture $sample"
    }
    $trailing = '[1],"other":[2]'
    Assert-Plan ((New-AiwRunOutputField -Text $trailing).value -ceq $trailing) 'Malformed array was decoded'
    Write-Output 'PASS array decoding, schema serialization and readback'

    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
        # A real Job Object fixture edits the config after launch. The second
        # process must still match the original preview and receive no stderr.
        $live = Invoke-Checked { & $launcher run -ConfigPath $policyPath -ExpectedPlanId $preview.planId -Prompt never-print -Json }
        Assert-Plan ($live.planId -ceq $preview.planId -and $live.attempts.Count -eq 2) 'Windows dispatch diverged from preview'
        Assert-Plan ($live.selection.worker -eq 'second') 'Windows recovery selected the wrong worker'
        Assert-Plan ($live.output -is [array]) 'Windows recovery lost the JSON array boundary'
        Assert-Plan ($live.output.Count -eq 1) 'Windows recovery returned the wrong item count'
        Assert-Plan ($live.output[0] -ceq 'recovered') 'Windows recovery changed the item value'
        Assert-Plan ($live.attempts[0].childExitCode -eq 7 -and $live.attempts[0].diagnostics) 'Child evidence missing'
        Assert-Plan ([IO.File]::ReadAllText($policyPath) -eq '{}') 'Fixture did not change the on-disk config'
        [IO.File]::WriteAllText($policyPath, $originalPolicy)
        Write-Output 'PASS Windows contained launch, policy snapshot, stdin and artifact fallback'
    }

    # Simulate outcomes at the native boundary to exercise the same execution
    # loop on every host without creating a real worker or waiting for timeout.
    function Invoke-NativeWorker {
        param($FilePath, $Arguments, $Directory, $ProcessTimeoutSeconds,
            $ProcessTimeoutMilliseconds, $StandardInputText, [switch]$AllowBatchWorker)
        $script:launches++
        $first = $script:launches -eq 1
        if (($Arguments -join ' ') -match 'never-print') { throw 'Prompt appeared in argv' }
        if ($first) {
            if ($StandardInputText -cne 'never-print' -or $env:CLAUDE_CONFIG_DIR -ne (Join-Path $tempRoot 'private-dir')) {
                throw 'Missing stdin or profile binding'
            }
        } else {
            $script:artifactPath = $Arguments[1] -replace '^Read and follow the complete work order in ', '' -replace '\.$', ''
            if ([IO.File]::ReadAllText($script:artifactPath) -cne 'never-print') {
                throw 'Artifact binding changed'
            }
        }
        $timedOut = $first -and $scenario -like 'timeout*'
        return [pscustomobject]@{
            ExitCode = if ($timedOut) { 124 } elseif ($first) { 7 } else { 0 }
            StandardError = if ($scenario -eq 'permission') { 'permission denied' } else { 'never-print' }
            StandardOutput = if ($first) { '' } else { '["recovered"]' }
            TimedOut = $timedOut
            ReadTimedOut = $false
            TerminationSucceeded = $true
            TreeTerminationConfirmed = $scenario -ne 'timeout_unconfirmed'
            ContainmentApplied = $true
            DurationMs = 1
        }
    }
    $request = [pscustomobject]@{
        command = 'dispatch.plan'
        productVersion = $script:AiwVersion
        configPath = $policyPath
        worker = ''
        profile = ''
        route = ''
        mode = 'read'
        requiredCapabilities = @()
        promptText = 'never-print'
        workingDirectory = (Get-Location).Path
        timeoutSeconds = 600
        noFallback = $false
    }
    $oldProfile = [Environment]::GetEnvironmentVariable('CLAUDE_CONFIG_DIR')
    $dispatch = Invoke-AiwCore -Request $request
    Assert-Plan ($dispatch.preview.planId -ceq $preview.planId) 'Prompt affected plan identity'
    foreach ($scenario in @('recover','permission','timeout_unconfirmed','timeout_confirmed','unavailable')) {
        $script:launches = 0
        $script:artifactPath = $null
        if ($scenario -eq 'unavailable') { Remove-Item -LiteralPath (Join-Path $tempRoot 'agy.ps1') }
        $outcome = Invoke-AiwDispatch -Dispatch $dispatch -Request $request -RunStopwatch ([Diagnostics.Stopwatch]::StartNew())
        $result = $outcome.result
        Assert-Plan ([string][Environment]::GetEnvironmentVariable('CLAUDE_CONFIG_DIR') -ceq [string]$oldProfile) 'Environment overlay escaped'
        Assert-Plan ((ConvertTo-Json $result -Depth 15) -notmatch 'never-print') 'Private stream escaped'
        if ($scenario -in @('recover','timeout_confirmed')) {
            Assert-Plan ($script:launches -eq 2 -and $result.ok -and $result.selection.worker -eq 'second') 'Allowed fallback failed'
            Assert-Plan ($script:artifactPath -and -not (Test-Path -LiteralPath (Split-Path -Parent $script:artifactPath))) 'Temporary prompt survived recovery'
            Assert-Plan ($result.output -is [array] -and $result.output[0] -eq 'recovered') 'Singleton JSON array lost its shape'
        } else {
            $reason = switch ($scenario) {
                'permission' { 'failure_forbidden' }
                'timeout_unconfirmed' { 'termination_unconfirmed' }
                'unavailable' { 'candidate_unavailable' }
            }
            Assert-Plan ($script:launches -eq 1 -and $result.selection.worker -eq 'first' -and $result.fallback.stopReason -eq $reason) "Unsafe retry in $scenario"
        }
    }
    $foreign = Join-Path $tempRoot ('aiw-google-' + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($foreign)
    $rejected = $false
    try { Remove-AiwTemporaryDirectory -Path $foreign } catch { $rejected = $true }
    Assert-Plan ($rejected -and (Test-Path -LiteralPath $foreign)) 'Nested foreign directory was removed'
    $clock = [pscustomobject]@{ElapsedMilliseconds = 600001}
    $clock | Add-Member -MemberType ScriptMethod -Name Stop -Value {}
    $expired = (Invoke-AiwDispatch -Dispatch $dispatch -Request $request -RunStopwatch $clock).result
    Assert-Plan ($expired.exitCode -eq 124 -and $expired.attempts.Count -eq 0 -and -not $expired.containmentApplied) 'Expired budget fabricated a launch'
    Assert-Plan ((New-AiwRunOutputField -Text '[]').value -is [array]) 'Empty JSON array lost its shape'
    Assert-Plan ((New-AiwRunOutputField -Text '[incomplete').value -ceq '[incomplete') 'Raw text changed'
    Write-Output "PASS simulated deadlines, disappearance, permissions and recovery ($script:checks assertions total)"
} finally {
    foreach ($name in $previous.Keys) {
        [Environment]::SetEnvironmentVariable($name, $previous[$name])
    }
    Remove-Item -LiteralPath $tempRoot -Recurse -Force
}
# The last intentional preflight failure must not become the CI step exit code.
exit 0
