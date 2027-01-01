$ErrorActionPreference='Stop'
$SourceRoot=Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$TestRoot=Join-Path ([System.IO.Path]::GetTempPath()) ('halveth-triad-test-'+[guid]::NewGuid().ToString('N'))
$Fixture=Join-Path $TestRoot 'engine-repository'
$Foreign=Join-Path $TestRoot 'caller-repository'
$Shell=(Get-Process -Id $PID).Path

function Assert-Runtime($Condition,[string]$Message){
    if(!$Condition){throw $Message}
}
function Invoke-TestGit([string]$Directory,[string[]]$Arguments){
    $SavedPreference=$ErrorActionPreference
    try{
        $ErrorActionPreference='Continue'
        $Result=@(& git -C $Directory @Arguments 2>&1)
        $ExitCode=$LASTEXITCODE
    }finally{$ErrorActionPreference=$SavedPreference}
    if($ExitCode -ne 0){throw ('Test fixture Git failed: '+($Arguments -join ' '))}
    return $Result
}
function Invoke-TestEngine([string]$Engine,[string]$Log,[switch]$VerifyHistory){
    $PreviousErrorActionPreference=$ErrorActionPreference
    try{
        # Windows PowerShell 5.1 converts expected child stderr into an ErrorRecord.
        # Preserve it in the test log and inspect the exit code; the engine itself
        # still fails closed under its own Stop preference.
        $ErrorActionPreference='Continue'
        $EngineArgs=@('-Cycles','1')
        if($VerifyHistory){$EngineArgs+='-VerifyHistory'}
        & $Shell -NoProfile -NonInteractive -File $Engine @EngineArgs *> $Log
        return $LASTEXITCODE
    }finally{$ErrorActionPreference=$PreviousErrorActionPreference}
}

try{
    New-Item -ItemType Directory -Path (Join-Path $Fixture 'scripts'),(Join-Path $Fixture 'constellation'),$Foreign -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $SourceRoot 'scripts/Invoke-Triad.ps1') -Destination (Join-Path $Fixture 'scripts/Invoke-Triad.ps1')
    Copy-Item -LiteralPath (Join-Path $SourceRoot 'constellation/TRIAD.json') -Destination (Join-Path $Fixture 'constellation/TRIAD.json')
    Set-Content -LiteralPath (Join-Path $Fixture '.gitignore') -Value '.triad-runtime/' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $Foreign 'caller.txt') -Value 'Unrelated caller repository' -Encoding UTF8
    foreach($Directory in @($Fixture,$Foreign)){
        Invoke-TestGit $Directory @('init','-b','main') | Out-Null
        Invoke-TestGit $Directory @('add','.') | Out-Null
        Invoke-TestGit $Directory @('-c','user.name=Local Test','-c','user.email=fixture@example.invalid','commit','-m','Local synthetic fixture') | Out-Null
    }
    $ExpectedHead=(Invoke-TestGit $Fixture @('rev-parse','HEAD') | Out-String).Trim()
    $ForeignHead=(Invoke-TestGit $Foreign @('rev-parse','HEAD') | Out-String).Trim()
    Set-Content -LiteralPath (Join-Path $Fixture '.triad-runtime-notes.txt') -Value 'Source with a similar prefix must remain visible.' -Encoding UTF8
    $Engine=Join-Path $Fixture 'scripts/Invoke-Triad.ps1'
    Push-Location $Foreign
    try{
        $EngineExit=Invoke-TestEngine $Engine (Join-Path $TestRoot 'valid.log')
        Assert-Runtime ($EngineExit -eq 0) 'The bound engine failed from a foreign working directory.'
        Assert-Runtime ((Get-Location).Path -eq $Foreign) 'The engine changed its caller location.'
    }finally{Pop-Location}
    $StatePath=Join-Path $Fixture '.triad-runtime/STATE.json'
    $State=Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
    Assert-Runtime ($State.OBSERVATION.head -eq $ExpectedHead) 'Runtime HEAD belongs to the caller instead of the engine.'
    Assert-Runtime ($State.OBSERVATION.changed_files -contains '.triad-runtime-notes.txt') 'A source file with a similar runtime prefix was hidden.'
    Assert-Runtime (@($State.OBSERVATION.changed_files | Where-Object {$_ -like '.triad-runtime/*'}).Count -eq 0) 'Generated runtime observations leaked into source changes.'
    Assert-Runtime (@(Invoke-TestGit $Foreign @('status','--porcelain')).Count -eq 0) 'The unrelated caller repository was changed.'

    Assert-Runtime ($State.CONTINUITY.history_state -eq 'FIRST_OBSERVATION' -and $State.DECISION.selected -eq 'VERIFY_DIFF') 'The first cycle did not classify the dirty fixture.'
    Assert-Runtime ((Invoke-TestEngine $Engine (Join-Path $TestRoot 'same-head.log')) -eq 0) 'Repeat cycle failed.'
    $Repeat=Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
    Assert-Runtime ($Repeat.CONTINUITY.history_state -eq 'SAME_HEAD' -and $Repeat.DECISION.selected -eq 'VERIFY_DIFF') 'Unchanged history unexpectedly requires review.'
    Invoke-TestGit $Fixture @('-c','user.name=Local Test','-c','user.email=fixture@example.invalid','commit','--allow-empty','-m','Change history with identical source files') | Out-Null
    Assert-Runtime ((Invoke-TestEngine $Engine (Join-Path $TestRoot 'changed-head.log')) -eq 0) 'History transition failed.'
    $Changed=Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
    Assert-Runtime (($Changed.OBSERVATION.changed_files -join '|') -ceq ($Repeat.OBSERVATION.changed_files -join '|')) 'The controlled file list changed.'
    Assert-Runtime ($Changed.DECISION.selected -eq 'VERIFY_DIFF_AND_REVIEW_HISTORY' -and $Changed.DECISION.previous_head -eq $ExpectedHead -and $Changed.DECISION.observed_head -ne $ExpectedHead) 'DECISION ignored changed history with the same dirty file list.'
    $ExpectedHead=$Changed.OBSERVATION.head
    Assert-Runtime ((Invoke-TestEngine $Engine (Join-Path $TestRoot 'pending.log')) -eq 0) 'Restart with an open review failed.'
    $Pending=Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
    Assert-Runtime ($Pending.CONTINUITY.history_state -eq 'SAME_HEAD' -and $Pending.DECISION.selected -eq 'VERIFY_DIFF_AND_REVIEW_HISTORY') 'Restart forgot the open review of the unchanged revision.'
    Assert-Runtime ($Pending.DECISION.history_review.status -eq 'PENDING' -and $null -eq $Pending.DECISION.history_review.checked_at) 'An observation was recorded as a successful review.'
    $FirstHead=$Changed.DECISION.previous_head
    $CommitArgs=@('-c','user.name=Local Test','-c','user.email=fixture@example.invalid','commit','--allow-empty','-m')
    Invoke-TestGit $Fixture ($CommitArgs+@('Intermediate, unobserved')) | Out-Null
    $Intermediate=(Invoke-TestGit $Fixture @('rev-parse','HEAD') | Out-String).Trim()
    Invoke-TestGit $Fixture ($CommitArgs+@('Third observed revision')) | Out-Null
    $Third=(Invoke-TestGit $Fixture @('rev-parse','HEAD') | Out-String).Trim()
    # A partial restore may retain the active pointer but omit its evidence.
    # Even when HEAD moves again, keep the inconsistent receipt for recovery.
    $OriginalPending=[IO.File]::ReadAllBytes($StatePath)
    $Pending.history_reviews=@()
    $Pending | ConvertTo-Json -Depth 15 | Set-Content -LiteralPath $StatePath -Encoding UTF8
    $Broken=(Get-FileHash -LiteralPath $StatePath -Algorithm SHA256).Hash
    Assert-Runtime ((Invoke-TestEngine $Engine (Join-Path $TestRoot 'orphaned.log')) -ne 0) 'A further commit silently discarded an orphaned review.'
    Assert-Runtime ((Get-FileHash -LiteralPath $StatePath -Algorithm SHA256).Hash -ceq $Broken) 'The orphaned review was overwritten.'
    [IO.File]::WriteAllBytes($StatePath,$OriginalPending)
    Assert-Runtime ((Invoke-TestEngine $Engine (Join-Path $TestRoot 'backlog.log')) -eq 0) 'Second transition failed.'
    $Backlog=Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
    Assert-Runtime (@($Backlog.history_reviews | Where-Object status -eq PENDING).Count -eq 2) 'The second transition lost the first open review.'
    Assert-Runtime ((Invoke-TestEngine $Engine (Join-Path $TestRoot 'verify.log') -VerifyHistory) -eq 0) 'Direct-parent checker failed to execute.'
    $Reviewed=Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
    $Positive=@($Reviewed.history_reviews | Where-Object status -eq PASSED)
    $Negative=$Reviewed.DECISION.history_review
    Assert-Runtime ($Positive.Count -eq 1 -and $Positive[0].previous -ceq $FirstHead -and $Positive[0].current -ceq $ExpectedHead -and $Positive[0].parents -ccontains $FirstHead) 'The successful direct-parent review lost its inputs or evidence.'
    Assert-Runtime ($Negative.status -eq 'FAILED' -and $Negative.previous -ceq $ExpectedHead -and $Negative.current -ceq $Third -and $Negative.parents -ccontains $Intermediate -and $Negative.parents -cnotcontains $ExpectedHead) 'The non-direct transition received an incorrect result.'
    Assert-Runtime ((Invoke-TestEngine $Engine (Join-Path $TestRoot 'repeat-negative.log')) -eq 0) 'Restart after negative review failed.'
    $Reused=Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
    Assert-Runtime ($Reused.DECISION.history_review.status -eq 'FAILED' -and $Reused.DECISION.history_review.checked_at -ceq $Negative.checked_at -and $Reused.DECISION.history_review_action -eq 'REUSED') 'The negative result was lost or treated as success at restart.'
    # Reopen an older state with unrelated display keys. Preserve the review.
    $LegacyState=$Reused | ConvertTo-Json -Depth 20 | ConvertFrom-Json -AsHashtable
    $LegacyState.schema='HALVETH_TRIAD_RUNTIME_R1_2'
    foreach($Key in @('OBSERVATION','CONTINUITY','DECISION')){
        $LegacyState['old_'+$Key]=$LegacyState[$Key]
        $LegacyState.Remove($Key)
    }
    $LegacyState['duplicate']=@{head=$Third}
    $LegacyState | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $StatePath -Encoding UTF8
    $Before=(Get-FileHash -LiteralPath $StatePath).Hash
    Assert-Runtime ((Invoke-TestEngine $Engine (Join-Path $TestRoot 'ambiguous.log')) -ne 0) 'Ambiguous roles accepted.'
    Assert-Runtime ((Get-FileHash -LiteralPath $StatePath).Hash -eq $Before) 'Ambiguous state was overwritten.'
    $LegacyState.Remove('duplicate')
    $LegacyState | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $StatePath -Encoding UTF8
    Assert-Runtime ((Invoke-TestEngine $Engine (Join-Path $TestRoot 'resume.log')) -eq 0) 'R1_2 resume failed.'
    $Resumed=Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
    Assert-Runtime ($Resumed.schema -ceq 'HALVETH_TRIAD_RUNTIME_R1_3' -and $Resumed.DECISION.history_review.status -ceq 'FAILED') 'Review lost during migration.'
    # A legacy receipt can contain a pending request, with no evidence of completion.
    $Legacy=@{schema='HALVETH_TRIAD_RUNTIME_R1_1';oldA=@{head=$Third};oldB=@{selected='REVIEW_HISTORY';previous_head=$Intermediate;observed_head=$Third}}
    $Legacy | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $StatePath -Encoding UTF8
    Assert-Runtime ((Invoke-TestEngine $Engine (Join-Path $TestRoot 'legacy.log')) -eq 0) 'Legacy review import failed.'
    $Imported=Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
    Assert-Runtime ($Imported.DECISION.history_review.status -eq 'PENDING' -and $Imported.DECISION.history_review.previous -ceq $Intermediate) 'Legacy request incorrectly became a verified result.'
    Assert-Runtime ((Invoke-TestEngine $Engine (Join-Path $TestRoot 'corrected-verify.log') -VerifyHistory) -eq 0) 'Corrected question could not be checked.'
    $Corrected=Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
    Assert-Runtime ($Corrected.DECISION.history_review.status -eq 'PASSED' -and $Corrected.DECISION.history_review.current -ceq $Third -and $Corrected.DECISION.history_review.checker -eq 'git-raw-direct-parent/v1') 'A different source for the same target reused the wrong verdict.'
    $StampPattern='"checked_at"\s*:\s*"([^"]+)"'
    $StampBefore=[regex]::Match([IO.File]::ReadAllText($StatePath),$StampPattern).Groups[1].Value
    Assert-Runtime ((Invoke-TestEngine $Engine (Join-Path $TestRoot 'repeat-positive.log')) -eq 0) 'Restart after successful review failed.'
    $Again=Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
    Assert-Runtime ($Again.DECISION.history_review_action -eq 'REUSED' -and $Again.DECISION.selected -eq 'VERIFY_DIFF' -and $Again.DECISION.history_review.checked_at -ceq $Corrected.DECISION.history_review.checked_at) 'The prior matching result was not used.'
    $StampAfter=[regex]::Match([IO.File]::ReadAllText($StatePath),$StampPattern).Groups[1].Value
    Assert-Runtime ($StampBefore -cmatch '\.\d{7}\+00:00$' -and $StampAfter -ceq $StampBefore) 'The timestamp text changed under the local time zone or at restart.'
    $Missing='f'*40
    $Legacy.oldA.head=$Missing
    $Legacy.oldB.observed_head=$Missing
    $Legacy | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $StatePath -Encoding UTF8
    Assert-Runtime ((Invoke-TestEngine $Engine (Join-Path $TestRoot 'missing-object.log') -VerifyHistory) -ne 0) 'Unavailable local evidence was accepted.'
    $AfterError=Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
    $Unresolved=@($AfterError.history_reviews | Where-Object status -eq CHECK_ERROR)
    Assert-Runtime ($Unresolved.Count -eq 1 -and $Unresolved[0].current -ceq $Missing -and $null -eq $Unresolved[0].checked_at -and $AfterError.DECISION.history_review.status -eq 'FAILED') 'A missing target acquired a verdict or obscured an independent result.'
    Assert-Runtime ((Invoke-TestEngine $Engine (Join-Path $TestRoot 'missing-restart.log')) -eq 0) 'Checker error prevented later observation.'
    $AfterRestart=Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
    Assert-Runtime (@($AfterRestart.history_reviews | Where-Object status -eq CHECK_ERROR).Count -eq 1) 'The checker error was forgotten at restart.'
    $ExpectedHead=$Third
    Set-Content -LiteralPath $StatePath -Value '{' -Encoding UTF8
    Assert-Runtime ((Invoke-TestEngine $Engine (Join-Path $TestRoot 'malformed-prior.log')) -eq 0) 'Malformed prior state prevented observation.'
    $Recovered=Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
    Assert-Runtime ($Recovered.CONTINUITY.history_state -eq 'UNREADABLE_PRIOR_STATE' -and $Recovered.DECISION.selected -eq 'VERIFY_DIFF_AND_REVIEW_HISTORY') 'A damaged receipt silently bypassed history review.'
    Assert-Runtime ((Invoke-TestEngine $Engine (Join-Path $TestRoot 'unknown-anchor.log') -VerifyHistory) -eq 0) 'Unknown anchor could not be retained.'
    $Unknown=Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
    Assert-Runtime ($Unknown.DECISION.history_review.status -eq 'UNKNOWN_BASELINE' -and $Unknown.DECISION.selected -eq 'VERIFY_DIFF_AND_REVIEW_HISTORY') 'A later observation invented a trusted anchor.'
    Write-Host 'HISTORY REVIEW RESTART, BACKLOG, MIGRATION, REUSE : PASS'

    $Before=(Get-FileHash -LiteralPath $StatePath -Algorithm SHA256).Hash
    $LedgerPath=Join-Path $Fixture '.triad-runtime/LEDGER.jsonl'
    $BeforeLedger=(Get-FileHash -LiteralPath $LedgerPath -Algorithm SHA256).Hash
    $Overrides=@{
        GIT_DIR=(Join-Path $Foreign '.git')
        GIT_WORK_TREE=$Fixture
        GIT_INDEX_FILE=(Join-Path $Foreign '.git/index')
        GIT_COMMON_DIR=(Join-Path $Foreign '.git')
        GIT_OBJECT_DIRECTORY=(Join-Path $Foreign '.git/objects')
        GIT_ALTERNATE_OBJECT_DIRECTORIES=(Join-Path $Foreign '.git/objects')
        GIT_NAMESPACE='synthetic-other-namespace'
    }
    $SavedEnvironment=@{}
    foreach($Name in $Overrides.Keys){
        $SavedEnvironment[$Name]=@{
            Present=(Test-Path -LiteralPath ('Env:'+$Name))
            Value=[Environment]::GetEnvironmentVariable($Name,'Process')
        }
    }
    $Cases=@(@{GIT_DIR=$Overrides.GIT_DIR;GIT_WORK_TREE=$Overrides.GIT_WORK_TREE})
    foreach($Name in ($Overrides.Keys | Sort-Object)){$Cases+=@{$Name=$Overrides[$Name]}}
    try{
        foreach($Case in $Cases){
            foreach($Name in $Overrides.Keys){Remove-Item -LiteralPath ('Env:'+$Name) -ErrorAction SilentlyContinue}
            foreach($Name in $Case.Keys){[Environment]::SetEnvironmentVariable($Name,$Case[$Name],'Process')}
            $OverrideLog=Join-Path $TestRoot 'override-rejected.log'
            $EngineExit=Invoke-TestEngine $Engine $OverrideLog
            $Observed=(Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json).OBSERVATION.head
            Assert-Runtime ($EngineExit -ne 0) ('Repository overrides were accepted: own HEAD '+$ExpectedHead+', foreign HEAD '+$ForeignHead+', runtime HEAD '+$Observed)
            $Rejection=Get-Content -LiteralPath $OverrideLog -Raw
            Assert-Runtime ($Rejection -match 'Repository override environment variables') ('Override rejection was not explicit: '+$Rejection)
            Assert-Runtime ((Get-FileHash -LiteralPath $StatePath -Algorithm SHA256).Hash -eq $Before) 'Rejected overrides changed the prior runtime receipt.'
            Assert-Runtime ((Get-FileHash -LiteralPath $LedgerPath -Algorithm SHA256).Hash -eq $BeforeLedger) 'Rejected overrides changed the prior runtime ledger.'
            foreach($Name in $Case.Keys){Assert-Runtime ([Environment]::GetEnvironmentVariable($Name,'Process') -eq $Case[$Name]) 'The caller override environment changed.'}
        }
    }finally{
        foreach($Name in $Overrides.Keys){
            if($SavedEnvironment[$Name].Present){
                [Environment]::SetEnvironmentVariable($Name,$SavedEnvironment[$Name].Value,'Process')
            }else{Remove-Item -LiteralPath ('Env:'+$Name) -ErrorAction SilentlyContinue}
        }
    }
    Set-Content -LiteralPath (Join-Path $Fixture 'staged.txt') -Value 'Trailing whitespace must fail verification.  ' -Encoding UTF8
    Invoke-TestGit $Fixture @('add','staged.txt') | Out-Null
    $EngineExit=Invoke-TestEngine $Engine (Join-Path $TestRoot 'rejected.log')
    Assert-Runtime ($EngineExit -ne 0) 'Staged whitespace errors were falsely accepted.'
    Assert-Runtime ((Get-FileHash -LiteralPath $StatePath -Algorithm SHA256).Hash -eq $Before) 'A failed native Git check replaced the successful state receipt.'
    Write-Host 'TRIAD RUNTIME BINDING : PASS'
    Write-Host 'NATIVE GIT FAILURE   : PASS'
    Write-Host 'CALLER PRESERVED     : PASS'
    Write-Host 'GIT OVERRIDES REJECTED: PASS'
}finally{
    # The only recursively removed object is this test's fresh, literal temp root.
    $ResolvedTestRoot=[System.IO.Path]::GetFullPath($TestRoot)
    $ResolvedTemp=[System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath()).TrimEnd([char[]]'\/')
    if(!$ResolvedTestRoot.StartsWith($ResolvedTemp+[System.IO.Path]::DirectorySeparatorChar,[System.StringComparison]::OrdinalIgnoreCase) -or !(Split-Path -Leaf $ResolvedTestRoot).StartsWith('halveth-triad-test-')){
        throw 'Test cleanup target was outside the expected temporary root.'
    }
    if(Test-Path -LiteralPath $ResolvedTestRoot){Remove-Item -LiteralPath $ResolvedTestRoot -Recurse -Force}
}

# Actions' PowerShell wrapper forwards LASTEXITCODE after the script returns.
# All assertions and cleanup succeeded; the intentionally rejected child is not
# the outcome of this test process. Uncaught assertion/cleanup errors never reach here.
exit 0
