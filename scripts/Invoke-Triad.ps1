param(
    [string]$Intent='improve the local HALVETH constellation',
    [ValidateRange(1,100)]
    [int]$Cycles=3,
    [switch]$VerifyHistory
)

$ErrorActionPreference='Stop'

$Repo=Split-Path -Parent (
    Split-Path -Parent $MyInvocation.MyCommand.Path
)

# Git -C selects a working directory, but these variables can still redirect
# repository identity, index or object lookup. Reject their presence explicitly;
# leave the caller's environment unchanged and report names rather than values.
$RepositoryOverrideNames=@(
    'GIT_DIR',
    'GIT_WORK_TREE',
    'GIT_INDEX_FILE',
    'GIT_COMMON_DIR',
    'GIT_OBJECT_DIRECTORY',
    'GIT_ALTERNATE_OBJECT_DIRECTORIES',
    'GIT_NAMESPACE'
)
$ActiveOverrides=@($RepositoryOverrideNames | Where-Object {
    Test-Path -LiteralPath ('Env:'+$_)
})
if($ActiveOverrides.Count -gt 0){
    throw ('Repository override environment variables are set: '+($ActiveOverrides -join ', ')+'. Start the engine in a repository-default environment.')
}

# Every source observation belongs to the repository containing this script,
# independently of the caller's current working directory. Native Git failures
# must stop the run instead of turning an error string into a runtime receipt.
function Invoke-RepoGit {
    param([string[]]$GitArguments)
    $Output=@(& git -C $Repo @GitArguments 2>&1)
    $GitExitCode=$LASTEXITCODE
    if($GitExitCode -ne 0){
        throw ('Repository observation failed (git '+($GitArguments -join ' ')+', exit '+$GitExitCode+').')
    }
    return $Output
}

$GitRoot=(Invoke-RepoGit -GitArguments @('rev-parse','--show-toplevel') | Out-String).Trim()
$ExpectedRoot=[System.IO.Path]::GetFullPath($Repo).TrimEnd([char[]]'\/')
$ActualRoot=[System.IO.Path]::GetFullPath($GitRoot).TrimEnd([char[]]'\/')
if($ActualRoot -ne $ExpectedRoot){
    throw 'The TRIAD engine must run from its own Git repository root.'
}

$RegistryPath=Join-Path $Repo 'constellation\TRIAD.json'

$Registry=Get-Content `
    -LiteralPath $RegistryPath `
    -Raw |
ConvertFrom-Json


# ============================================================
# RUNTIME MEMORY
#
# Important:
# Runtime observations do NOT live in the tracked source tree.
# ============================================================

$RuntimeDir=Join-Path $Repo '.triad-runtime'

New-Item `
    -ItemType Directory `
    -Path $RuntimeDir `
    -Force |
Out-Null

$StatePath=Join-Path $RuntimeDir 'STATE.json'
$LedgerPath=Join-Path $RuntimeDir 'LEDGER.jsonl'
$Checker='git-raw-direct-parent/v1'
$OidPattern='\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z'
$StateSchemas=@('HALVETH_TRIAD_RUNTIME_R1','HALVETH_TRIAD_RUNTIME_R1_1','HALVETH_TRIAD_RUNTIME_R1_2','HALVETH_TRIAD_RUNTIME_R1_3')

function Write-TriadState($State){
    $TempState=Join-Path $RuntimeDir ('STATE.'+[guid]::NewGuid().ToString('N')+'.tmp')
    try{
        $State | ConvertTo-Json -Depth 15 | Set-Content -LiteralPath $TempState -Encoding UTF8
        if([IO.File]::Exists($StatePath)){
            [IO.File]::Replace($TempState,$StatePath,[System.Management.Automation.Language.NullString]::Value)
        }else{
            [IO.File]::Move($TempState,$StatePath)
        }
    }finally{
        if([IO.File]::Exists($TempState)){[IO.File]::Delete($TempState)}
    }
}

function Get-OrAddReview($Reviews,$Previous,$Current){
    foreach($Review in $Reviews){
        if($Review.current -ceq $Current -and $Review.previous -ceq $Previous){return $Review}
    }
    $Review=[pscustomobject]@{
        checker=$Checker
        previous=$Previous
        current=$Current
        status=if($null -eq $Previous){'UNKNOWN_BASELINE'}else{'PENDING'}
        parents=@()
        checked_at=$null
    }
    [void]$Reviews.Add($Review)
    return $Review
}

function Read-HistoryReviews($Prior){
    $Reviews=[System.Collections.ArrayList]::new()
    if($Prior.schema -cin @('HALVETH_TRIAD_RUNTIME_R1_2','HALVETH_TRIAD_RUNTIME_R1_3')){
        $Keys=[System.Collections.Generic.HashSet[string]]::new()
        if($Prior.history_reviews -isnot [array]){throw 'History review list is missing or damaged.'}
        foreach($Review in $Prior.history_reviews){
            $Checked=$Review.status -cin @('PASSED','FAILED')
            if($Review.checker -cne $Checker -or $Review.current -isnot [string] -or $Review.current -cnotmatch $OidPattern -or
                ($null -ne $Review.previous -and ($Review.previous -isnot [string] -or $Review.previous -cnotmatch $OidPattern)) -or
                $Review.status -cnotin @('UNKNOWN_BASELINE','PENDING','CHECK_ERROR','PASSED','FAILED') -or
                (($Review.status -ceq 'UNKNOWN_BASELINE') -ne ($null -eq $Review.previous)) -or
                $Review.parents -isnot [array] -or @($Review.parents | Where-Object {$_ -isnot [string] -or $_ -cnotmatch $OidPattern}).Count -or
                ($Checked -ne ($null -ne $Review.checked_at)) -or (!$Checked -and $Review.parents.Count) -or
                ($Checked -and (($Review.status -ceq 'PASSED') -ne ($Review.parents -ccontains $Review.previous)))){
                throw 'Unrecognized or inconsistent local history evidence. The saved state was preserved.'
            }
            if(!$Keys.Add(('{0}/{1}' -f $Review.previous,$Review.current))){throw 'Duplicate history review.'}
            if($Checked){
                # PowerShell can deserialize ISO dates in the host's local time zone.
                # Preserve the original checker timestamp across hosts and restarts.
                if($Review.checked_at -is [string]){
                    $Stamp=[DateTimeOffset]::ParseExact($Review.checked_at,'o',[Globalization.CultureInfo]::InvariantCulture)
                }else{
                    $Stamp=[DateTimeOffset]$Review.checked_at
                }
                $Review.checked_at=$Stamp.ToUniversalTime().ToString('o',[Globalization.CultureInfo]::InvariantCulture)
            }
            [void]$Reviews.Add($Review)
        }
        # Validate the saved observation before processing a new HEAD. A newer
        # transition must not replace an orphaned request in a partial restore.
        $Active=$Prior.DECISION.history_review
        if($null -ne $Active){
            if($Active.current -cne $Prior.OBSERVATION.head -or !$Keys.Contains(('{0}/{1}' -f $Active.previous,$Active.current))){
                throw 'The saved active review has no matching evidence for the saved observation.'
            }
        }elseif(@($Reviews | Where-Object current -ceq $Prior.OBSERVATION.head).Count){
            throw 'Missing active history review for the saved revision.'
        }
    }elseif($Prior.schema -ceq 'HALVETH_TRIAD_RUNTIME_R1_1' -and
        $Prior.DECISION.selected -cin @('REVIEW_HISTORY','VERIFY_DIFF_AND_REVIEW_HISTORY') -and $Prior.OBSERVATION.head -cmatch $OidPattern){
        $Anchor=$null
        if($Prior.DECISION.observed_head -ceq $Prior.OBSERVATION.head -and $Prior.DECISION.previous_head -cmatch $OidPattern){
            $Anchor=$Prior.DECISION.previous_head
        }
        Get-OrAddReview $Reviews $Anchor $Prior.OBSERVATION.head | Out-Null
    }
    return ,$Reviews
}

function Test-DirectParent($Review){
    # Read the immutable commit header, independent of shallow boundaries and local replacement refs.
    $Command=@('--no-replace-objects','--no-lazy-fetch','cat-file')
    if((Invoke-RepoGit -GitArguments ($Command+@('-t',$Review.current))) -cne 'commit'){throw 'Review target is not a commit.'}
    $Object=Invoke-RepoGit -GitArguments ($Command+@('commit',$Review.current))
    $Parents=@(foreach($Line in $Object){
        if($Line -ceq ''){break}
        if($Line.StartsWith('parent ',[StringComparison]::Ordinal)){
            $Parent=$Line.Substring(7)
            if($Parent -cnotmatch $OidPattern){throw 'Invalid Git parent header.'}
            $Parent
        }
    })
    $Review.parents=$Parents
    $Review.checked_at=[DateTimeOffset]::UtcNow.ToString('o')
    $Review.status=if($Parents -ccontains $Review.previous){'PASSED'}else{'FAILED'}
}


# ============================================================
# REF / IDENTITY RESOLUTION
#
# LOCAL BRANCH
#       or
# GITHUB_HEAD_REF
#       or
# GITHUB_REF_NAME
#       or
# DETACHED@SHA
# ============================================================

function Get-TriadRef {

    $Local=@(
        Invoke-RepoGit -GitArguments @('branch','--show-current')
    )

    if(
        $Local.Count -gt 0 -and
        ![string]::IsNullOrWhiteSpace($Local[0])
    ){
        return $Local[0].Trim()
    }


    if(
        ![string]::IsNullOrWhiteSpace(
            $env:GITHUB_HEAD_REF
        )
    ){
        return $env:GITHUB_HEAD_REF.Trim()
    }


    if(
        ![string]::IsNullOrWhiteSpace(
            $env:GITHUB_REF_NAME
        )
    ){
        return $env:GITHUB_REF_NAME.Trim()
    }


    $Sha=@(
        Invoke-RepoGit -GitArguments @('rev-parse','--short','HEAD')
    )

    if(
        $Sha.Count -gt 0 -and
        ![string]::IsNullOrWhiteSpace($Sha[0])
    ){
        return (
            'DETACHED@'+
            $Sha[0].Trim()
        )
    }


    return 'UNKNOWN_REF'
}


# ============================================================
# SOURCE TREE CHANGES
#
# Runtime directory is excluded from perception.
# ============================================================

function Get-SourceChanges {

    $Rows=@(
        Invoke-RepoGit -GitArguments @('status','--porcelain=v1','--untracked-files=all','--','.',':(exclude).triad-runtime/')
    )

    return @(
        $Rows |
        ForEach-Object {

            if($_.Length -gt 3){

                $Path=$_.Substring(3).Trim()

                $Path
            }
        } |
        Where-Object {
            $_
        }
    )
}


# ============================================================
# LEDGER
# ============================================================

function Add-Ledger {

    param(
        [string]$Entity,
        [string]$Kind,
        [object]$Payload
    )

    $Entry=[ordered]@{

        time=(Get-Date).ToString('o')

        entity=$Entity

        kind=$Kind

        payload=$Payload
    }

    $Entry |
    ConvertTo-Json -Depth 12 -Compress |
    Add-Content `
        -LiteralPath $LedgerPath `
        -Encoding UTF8
}


# ============================================================
# OBSERVATION
# ============================================================

function Invoke-Snapshot {

    param(
        [string]$Intent
    )

    $Observation=[ordered]@{

        intent=$Intent

        ref=Get-TriadRef

        changed_files=@(
            Get-SourceChanges
        )

        head=(
            Invoke-RepoGit -GitArguments @('rev-parse','HEAD')
        ).Trim()

        unknown=@()
    }


    Add-Ledger `
        -Entity 'OBSERVATION' `
        -Kind 'OBSERVATION' `
        -Payload $Observation


    return $Observation
}


# ============================================================
# CONTINUITY
# ============================================================

function Invoke-HistoryState {

    param(
        $Observation,
        $Prior,
        $Reviews
    )

    $Recent=@(
        Invoke-RepoGit -GitArguments @('log','-5','--pretty=format:%H|%cI|%s')
    )


    $PreviousHead=$null
    $HistoryState='FIRST_OBSERVATION'
    if(Test-Path -LiteralPath $StatePath -PathType Leaf){
        $HistoryState='UNREADABLE_PRIOR_STATE'
        if($Prior.schema -cin $StateSchemas -and
           $Prior.OBSERVATION.head -is [string] -and $Prior.OBSERVATION.head -cmatch $OidPattern){
            $PreviousHead=$Prior.OBSERVATION.head
            $HistoryState=if($PreviousHead -ceq $Observation.head){'SAME_HEAD'}else{'HEAD_CHANGED'}
        }
    }
    $Review=$null
    if($HistoryState -in @('HEAD_CHANGED','UNREADABLE_PRIOR_STATE')){
        $Review=Get-OrAddReview $Reviews $PreviousHead $Observation.head
    }elseif($HistoryState -eq 'SAME_HEAD'){
        if($Prior.schema -cin @('HALVETH_TRIAD_RUNTIME_R1_2','HALVETH_TRIAD_RUNTIME_R1_3')){
            $Active=$Prior.DECISION.history_review
            if($null -ne $Active){
                $Review=$Reviews | Where-Object {$_.current -ceq $Observation.head -and $_.previous -ceq $Active.previous}
            }
        }elseif($Reviews.Count){$Review=$Reviews[0]}
    }

    $Continuity=[ordered]@{

        observation=$Observation

        recent_history=$Recent
        previous_head=$PreviousHead
        history_state=$HistoryState
        history_review=$Review
        history_review_required=($null -ne $Review -and $Review.status -cne 'PASSED')

        counter_readings=@(
            'current state may already be valid'
            'current state may require repair'
            'runtime telemetry must not be mistaken for source mutation'
            'missing context remains UNKNOWN until recovered'
        )

        preserve=@(
            'commit history'
            'source paths'
            'timestamps'
            'UNKNOWN'
        )
    }


    Add-Ledger `
        -Entity 'CONTINUITY' `
        -Kind 'CONTINUITY' `
        -Payload $Continuity


    return $Continuity
}


# ============================================================
# DECISION
# ============================================================

function Invoke-Decision {

    param(
        $Observation,
        $Continuity,
        $ReviewAction
    )

    $Dirty=$Observation.changed_files.Count -gt 0
    $ReviewHistory=$Continuity.history_review_required
    if($ReviewHistory){
        $Choice=if($Dirty){'VERIFY_DIFF_AND_REVIEW_HISTORY'}else{'REVIEW_HISTORY'}
        $Reason=switch($Continuity.history_review.status){
            'PENDING' {'The direct-parent question for these revisions is still open.'}
            'FAILED' {'The previous revision is absent from the raw parent list. Deeper ancestry is open.'}
            'CHECK_ERROR' {'The checker could not read the required local evidence. Retry when it is available.'}
            'UNKNOWN_BASELINE' {'The history review has no known prior revision.'}
        }
    }elseif($Dirty){
        $Choice='VERIFY_DIFF'
        $Reason='Source changes exist. Verify them before promotion.'
    }else{
        $Choice='OBSERVE'
        $Reason='The current worktree has no source changes to verify.'
    }
    $Decision=[ordered]@{
        selected=$Choice
        reversible=$true
        remote_write=$false
        reason=$Reason
        history_state=$Continuity.history_state
        previous_head=$Continuity.previous_head
        observed_head=$Observation.head
        history_review=$Continuity.history_review
        history_review_action=$ReviewAction
    }

    return $Decision
}


# ============================================================
# TRIAD CYCLES
# ============================================================

function Invoke-TriadCycle([int]$Cycle){
    Write-Host ''
    Write-Host (
        'TRIAD // CYCLE '+
        $Cycle
    ) -ForegroundColor Magenta


    $Snapshot=Invoke-Snapshot `
        -Intent $Intent


    $Prior=$null
    if(Test-Path -LiteralPath $StatePath -PathType Leaf){
        $PriorText=Get-Content -LiteralPath $StatePath -Raw -Encoding UTF8
        try{$Prior=$PriorText | ConvertFrom-Json -ErrorAction Stop}catch{
            # Preserve the damaged input when continuing with an unknown baseline.
            [IO.File]::Copy($StatePath,(Join-Path $RuntimeDir ('unreadable-state.'+[guid]::NewGuid().ToString('N')+'.json')))
        }
        if($null -ne $Prior.schema -and $Prior.schema -cnotin $StateSchemas){
            throw 'Unsupported saved state schema. The original state was preserved.'
        }
    }
    # Older snapshots used display labels as keys. Read the typed fields only.
    if($Prior.schema -cin $StateSchemas -and $Prior.schema -cne 'HALVETH_TRIAD_RUNTIME_R1_3'){
        $Parts=@($Prior.PSObject.Properties | Where-Object { $_.Value -is [pscustomobject] })
        $Snapshots=@($Parts | Where-Object { $_.Value.PSObject.Properties['head'] })
        $Decisions=@($Parts | Where-Object { $_.Value.PSObject.Properties['selected'] })
        if($Snapshots.Count -ne 1 -or $Decisions.Count -ne 1 -or $Snapshots[0].Name -eq $Decisions[0].Name){
            throw 'Cannot map saved observation and decision uniquely. Original state preserved.'
        }
        $Prior=[pscustomobject]@{
            schema=$Prior.schema
            OBSERVATION=$Snapshots[0].Value
            DECISION=$Decisions[0].Value
            history_reviews=$Prior.history_reviews
        }
    }
    $Reviews=Read-HistoryReviews $Prior
    $HistoryState=Invoke-HistoryState -Observation $Snapshot -Prior $Prior -Reviews $Reviews


    $Action=switch($HistoryState.history_review.status){
        'PASSED' {'REUSED'}
        'FAILED' {'REUSED'}
        'CHECK_ERROR' {'UNRESOLVED'}
        'PENDING' {'QUEUED'}
        'UNKNOWN_BASELINE' {'UNRESOLVED'}
        default {'NONE'}
    }
    $Decision=Invoke-Decision -Observation $Snapshot -Continuity $HistoryState -ReviewAction $Action
    if($Snapshot.changed_files.Count){
        Invoke-RepoGit -GitArguments @('diff','--check') | Out-Null
        Invoke-RepoGit -GitArguments @('diff','--cached','--check') | Out-Null
    }


    $State=[ordered]@{

        schema='HALVETH_TRIAD_RUNTIME_R1_3'
        history_reviews=$Reviews

        updated_at=(Get-Date).ToString('o')

        cycle=$Cycle

        intent=$Intent

        OBSERVATION=$Snapshot

        CONTINUITY=$HistoryState

        DECISION=$Decision
    }


    $CheckError=$false
    $Waiting=@($Reviews | Where-Object {$_.status -cin @('PENDING','CHECK_ERROR')})
    if($VerifyHistory -and $Waiting.Count){
        # A terminated checker leaves every request durably open for a retry.
        Write-TriadState $State
        foreach($Review in $Waiting){
            try{
                Test-DirectParent $Review
                if([object]::ReferenceEquals($Review,$HistoryState.history_review)){$Action='CHECKED'}
            }catch{
                $Review.status='CHECK_ERROR'
                $CheckError=$true
                if([object]::ReferenceEquals($Review,$HistoryState.history_review)){$Action='UNRESOLVED'}
            }
        }
        $HistoryState.history_review_required=($null -ne $HistoryState.history_review -and $HistoryState.history_review.status -cne 'PASSED')
        $Decision=Invoke-Decision -Observation $Snapshot -Continuity $HistoryState -ReviewAction $Action
        $State.DECISION=$Decision
    }
    Add-Ledger -Entity 'DECISION' -Kind 'DECISION' -Payload $Decision
    Write-TriadState $State
    if($CheckError){throw 'At least one direct-parent check could not read its Git object. The affected reviews remain open as CHECK_ERROR.'}


    Write-Host (
        'OBSERVATION  : '+
        $Snapshot.ref
    ) -ForegroundColor Cyan

    Write-Host (
        'CONTINUITY : '+
        $HistoryState.recent_history.Count+
        ' history anchors'
    ) -ForegroundColor Cyan

    Write-Host (
        'DECISION : '+
        $Decision.selected
    ) -ForegroundColor Green
}

$RunLock=[IO.File]::Open((Join-Path $RuntimeDir 'cycle.lock'),'OpenOrCreate','ReadWrite','None')
try{
    for($i=1; $i -le $Cycles; $i++){Invoke-TriadCycle $i}
}finally{$RunLock.Dispose()}


Write-Host ''
Write-Host 'TRIAD // COMPLETE' -ForegroundColor Magenta

Write-Host (
    'STATE  : '+
    $StatePath
) -ForegroundColor Cyan

Write-Host (
    'LEDGER : '+
    $LedgerPath
) -ForegroundColor Cyan
