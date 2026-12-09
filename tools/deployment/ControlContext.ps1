Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Deployment.ps1')
$script:ControlContextId = '{8b5699ab-dbc3-4ff7-82ed-8fbcbf7c8cf4}'

function Get-ControlContextKeys([string] $EndpointId) {
    $context = (Get-EndpointPath $EndpointId) + '\FxProperties\' + $script:ControlContextId
    @($context, ($context+'\Default'), ($context+'\User'), ($context+'\Volatile'))
}
function New-ControlContextPlan($Store, [string] $EndpointId) {
    $keys = @(Get-ControlContextKeys $EndpointId)
    $fx = (Get-EndpointPath $EndpointId) + '\FxProperties'
    if (-not $Store.Exists($fx)) { throw 'Endpoint effects store is absent.' }
    foreach ($key in $keys) { if ($Store.Exists($key)) { throw 'Contour context already exists; inspect/recover its journal.' } }
    $plan = [pscustomobject]@{
        Schema=1;Kind='ContourControlContext';EndpointId=$EndpointId;Keys=$keys
        Baseline=$Store.Snapshot($fx);ParentSecurity=$Store.Security($fx)
        Values=@(
            [pscustomobject]@{Path=$keys[0];Name=($script:EffectPrefix+'0');Type=1;Data=(ConvertTo-HexString '{00000000-0000-0000-0000-000000000000}')},
            [pscustomobject]@{Path=$keys[1];Name=($script:ControlContextId+',3');Type=4;Data='01000000'}
        )
    }
    Assert-ControlContextPlan $plan
    return $plan
}
function Assert-ControlContextPlan($Plan) {
    if ($Plan.Schema -ne 1 -or $Plan.Kind -cne 'ContourControlContext') { throw 'Invalid context plan schema.' }
    $keys = @(Get-ControlContextKeys $Plan.EndpointId)
    if (($Plan.Keys -join '|') -cne ($keys -join '|') -or @($Plan.Values).Count -ne 2) { throw 'Invalid context key/value scope.' }
    $a=$Plan.Values[0]; $b=$Plan.Values[1]
    if ($a.Path -cne $keys[0] -or $a.Name -cne ($script:EffectPrefix+'0') -or $a.Type -ne 1 -or
        $a.Data -cne (ConvertTo-HexString '{00000000-0000-0000-0000-000000000000}') -or
        $b.Path -cne $keys[1] -or $b.Name -cne ($script:ControlContextId+',3') -or $b.Type -ne 4 -or $b.Data -cne '01000000') {
        throw 'Invalid context provisioning values.'
    }
}
function New-ControlContextJournal($Plan) {
    Assert-ControlContextPlan $Plan
    [pscustomobject]@{Schema=1;Plan=$Plan;State='Prepared';KeyIntents=@();ValueIntents=@();RuntimeIntents=@();SavedProfileCleanup=$false;Conflicts=@()}
}
function Invoke-ControlContextApply($Store, $Journal, [string] $JournalPath, [switch] $AllowRestorePrivilege, [int] $FailAfter=-1, $RecoveredProfile=$null) {
    Assert-ControlContextPlan $Journal.Plan
    if ($Journal.State -ne 'Prepared') { throw 'Context journal has already been applied.' }
    $fx=(Get-EndpointPath $Journal.Plan.EndpointId)+'\FxProperties'
    if ($Store.Snapshot($fx) -cne $Journal.Plan.Baseline -or $Store.Security($fx) -cne $Journal.Plan.ParentSecurity) { throw 'Endpoint changed after context planning.' }
    $Journal.State='Applying'; Save-ContourJournal $Journal $JournalPath
    $operations=0
    foreach ($key in $Journal.Plan.Keys) {
        if ($Store.Exists($key)) { throw 'Context key appeared after planning.' }
        $Journal.KeyIntents+=@($key); Save-ContourJournal $Journal $JournalPath
        $Store.CreateControlContextKey($key,$AllowRestorePrivilege.IsPresent)
        if (++$operations -eq $FailAfter) { throw 'Injected context creation interruption.' }
    }
    for ($i=0; $i -lt $Journal.Plan.Values.Count; ++$i) {
        $value=$Journal.Plan.Values[$i]
        if ($null -ne $Store.Read($value.Path,$value.Name)) { throw 'Context value appeared after planning.' }
        $Journal.ValueIntents+=@($i); Save-ContourJournal $Journal $JournalPath
        $Store.Write($value.Path,$value.Name,$value.Type,$value.Data)
        if (-not (Test-RawEqual ($Store.Read($value.Path,$value.Name)) $value)) { throw 'Context value readback failed.' }
        if (++$operations -eq $FailAfter) { throw 'Injected context value interruption.' }
    }
    if ($null -ne $RecoveredProfile) {
        $user=$Journal.Plan.Keys[2];$name=$script:ControlContextId+',4'
        if ($RecoveredProfile.Type -ne 3 -or $null -ne $Store.Read($user,$name)) { throw 'Cannot restore saved endpoint EQ into the new User store.' }
        $Journal.SavedProfileCleanup=$true;Save-ContourJournal $Journal $JournalPath
        $Store.Write($user,$name,3,$RecoveredProfile.Data)
        if (-not (Test-RawEqual ($Store.Read($user,$name)) $RecoveredProfile)) { throw 'Recovered endpoint EQ did not persist.' }
    }
    if ($Store.Security($fx) -cne $Journal.Plan.ParentSecurity) { throw 'Existing endpoint security changed.' }
    $Journal.State='Provisioned'; Save-ContourJournal $Journal $JournalPath
}
function Invoke-ControlContextRestore($Store, $Journal, [string] $JournalPath) {
    # Caller must quiesce any APO worker using the context before restoration.
    Assert-ControlContextPlan $Journal.Plan
    if ($Journal.Schema -ne 1) { throw 'Unknown context journal schema.' }
    foreach ($key in $Journal.KeyIntents) { if ($Journal.Plan.Keys -cnotcontains $key) { throw 'Invalid context key intent.' } }
    foreach ($index in $Journal.ValueIntents) { if ([int]$index -notin @(0,1)) { throw 'Invalid context value intent.' } }
    $volatile=$Journal.Plan.Keys[3]
    # Preview request, status, and the engine identity published by current APOs.
    # Keep this explicit: unrelated values must still stop context deletion.
    $names=@(($script:ControlContextId+',1'),($script:ControlContextId+',2'),($script:ControlContextId+',5'))
    foreach ($name in $Journal.RuntimeIntents) { if ($names -cnotcontains $name) { throw 'Invalid runtime cleanup intent.' } }
    # Persistent user data is preserved unless this fresh-context experiment
    # explicitly journaled ownership before its first test Save. Older journals
    # have no such intent and must not remove saved settings.
    $savedCleanup=$false
    if ($Journal.PSObject.Properties.Name -contains 'SavedProfileCleanup') {
        if ($Journal.SavedProfileCleanup -isnot [bool]) { throw 'Invalid saved-profile cleanup intent.' }
        $savedCleanup=$Journal.SavedProfileCleanup
        if ($savedCleanup -and $Journal.KeyIntents -cnotcontains $Journal.Plan.Keys[2]) { throw 'Saved-profile cleanup requires a journaled new User store.' }
    }
    $Journal.State='Restoring'; $Journal.Conflicts=@(); Save-ContourJournal $Journal $JournalPath
    if ($Journal.KeyIntents -ccontains $volatile) {
        foreach ($name in $names) {
            try {
                $current=$Store.Read($volatile,$name)
                if ($null -ne $current) {
                    if ($Journal.RuntimeIntents -cnotcontains $name) { $Journal.RuntimeIntents+=@($name); Save-ContourJournal $Journal $JournalPath }
                    if (-not (Test-RawEqual ($Store.Read($volatile,$name)) $current)) { throw 'Preview property changed during recovery; stop the audio worker first.' }
                    $Store.DeleteValue($volatile,$name)
                }
            } catch { $Journal.Conflicts+=@($_.Exception.Message) }
        }
    }
    if ($savedCleanup) {
        $user=$Journal.Plan.Keys[2]; $name=$script:ControlContextId+',4'
        try {
            $current=$Store.Read($user,$name)
            if ($null -ne $current) {
                if (-not (Test-RawEqual ($Store.Read($user,$name)) $current)) { throw 'Saved settings changed during recovery; stop the test writer first.' }
                $Store.DeleteValue($user,$name)
            }
        } catch { $Journal.Conflicts+=@($_.Exception.Message) }
    }
    foreach ($i in @($Journal.ValueIntents | Sort-Object -Descending -Unique)) {
        $value=$Journal.Plan.Values[[int]$i]
        try {
            $current=$Store.Read($value.Path,$value.Name)
            if (Test-RawEqual $current $value) { $Store.DeleteValue($value.Path,$value.Name) }
            elseif ($null -ne $current) { $Journal.Conflicts+=@('Context provisioning value changed externally: '+$value.Name) }
        } catch { $Journal.Conflicts+=@($_.Exception.Message) }
    }
    foreach ($key in @($Journal.KeyIntents | Sort-Object Length -Descending -Unique)) {
        try { if (-not $Store.DeleteEmpty($key)) { $Journal.Conflicts+=@('Unrecognized context data retained: '+$key) } }
        catch { $Journal.Conflicts+=@($_.Exception.Message) }
    }
    $fx=(Get-EndpointPath $Journal.Plan.EndpointId)+'\FxProperties'
    # A device that Windows has removed entirely has no remaining context or
    # parent ACL to restore. Never recreate it just to finish uninstallation.
    if ($Store.Exists((Get-EndpointPath $Journal.Plan.EndpointId)) -and
        (-not $Store.Exists($fx) -or $Store.Security($fx) -cne $Journal.Plan.ParentSecurity)) {
        $Journal.Conflicts+=@('Existing endpoint security differs from baseline.')
    }
    $Journal.State=if ($Journal.Conflicts.Count -eq 0) { 'Restored' } else { 'RecoveryRequired' }
    Save-ContourJournal $Journal $JournalPath
    return $Journal.Conflicts.Count -eq 0
}

# The host establishes package ownership and holds the deployment mutex before
# mutation. Registry addresses always come from the selected render endpoint.
function Get-RenderContextEndpoints($Store) {
    $render='SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\Render'
    foreach ($name in $Store.SubKeys($render)) {
        $guid=[guid]::Empty
        if (-not [guid]::TryParseExact($name,'B',[ref]$guid)) { continue }
        $id='{0.0.0.00000000}.'+$guid.ToString('B')
        if ($Store.Exists((Get-ControlContextKeys $id)[0])) { $id }
    }
}

function Get-ContourEffectReferences($Store,[string]$Path) {
    if (-not $Store.Exists($Path)) { return }
    foreach ($entry in $Store.Entries($Path)) {
        if ($entry.Name -notlike ($script:EffectPrefix+'*')) { continue }
        $text=[Text.Encoding]::Unicode.GetString([Contour.Deployment.RegistryStore]::Decode($entry.Value.Data))
        foreach ($clsid in ($script:ClassIds+$script:ComponentClassIds)) {
            if ($text.IndexOf($clsid,[StringComparison]::OrdinalIgnoreCase) -ge 0) { $entry;break }
        }
    }
}

function Throw-ContextConflict([string]$Message) {
    $exception=[InvalidOperationException]::new($Message)
    $exception.Data['reason']='context_conflict'
    throw $exception
}

function Assert-RecoveryValue($Keys,$Entry) {
    $value=$Entry.Value
    if ($Entry.Path -ieq $Keys[0] -and $Entry.Name -ieq ($script:EffectPrefix+'0')) {
        if (Test-RawEqual $value ([pscustomobject]@{Type=1;Data=(ConvertTo-HexString ([guid]::Empty.ToString('B')))})) { return }
    } elseif ($Entry.Path -ieq $Keys[1] -and $Entry.Name -ieq ($script:ControlContextId+',3')) {
        if (Test-RawEqual $value ([pscustomobject]@{Type=4;Data='01000000'})) { return }
    } elseif (($Entry.Path -ieq $Keys[2] -and $Entry.Name -ieq ($script:ControlContextId+',4')) -or
        ($Entry.Path -ieq $Keys[3] -and $Entry.Name -in @(($script:ControlContextId+',1'),($script:ControlContextId+',2'),($script:ControlContextId+',5')))) {
        # Windows stores the serialized property as REG_BINARY. Keep the entire
        # saved property, including its Windows type envelope, byte for byte.
        if ($value.Type -eq 3 -and $value.Data -is [string] -and $value.Data.Length -le 2097152 -and
            $value.Data.Length % 2 -eq 0 -and $value.Data -cnotmatch '[^0-9A-F]') { return }
    }
    Throw-ContextConflict ('Unexpected context value at '+$Entry.Path+' ['+$Entry.Name+']. Its settings were kept.')
}

function Get-OrphanContextSnapshot($Store,[string]$EndpointId) {
    $keys=@(Get-ControlContextKeys $EndpointId)
    if (-not $Store.Exists($keys[0])) { return }
    $fx=(Get-EndpointPath $EndpointId)+'\FxProperties'
    $refs=@(Get-ContourEffectReferences $Store $fx)
    if ($refs.Count) { Throw-ContextConflict ('An audio effect still uses Contour on '+$EndpointId+' ['+$refs[0].Name+'].') }
    $existing=@(foreach ($key in $keys) {
        if (-not $Store.Exists($key)) { continue }
        foreach ($name in $Store.SubKeys($key)) {
            if ($keys -notcontains ($key+'\'+$name)) { Throw-ContextConflict ('Unrecognized context key was kept: '+$key+'\'+$name) }
        }
        [pscustomobject]@{Path=$key;Security=$Store.Security($key)}
    })
    $values=@($Store.Entries($keys[0]))
    foreach ($entry in $values) { Assert-RecoveryValue $keys $entry }
    [pscustomobject]@{Keys=$existing;Values=$values}
}

function Get-ContextBackupPath([string]$Directory,[string]$EndpointId,[ValidateSet('Install','Remove')]$Purpose) {
    $endpoint=Get-EndpointPath $EndpointId
    Join-Path $Directory ($Purpose+'-'+($endpoint.Split('\')[-1])+'.json')
}

function Read-ContextBackup([string]$Directory,[string]$EndpointId,[string]$Purpose) {
    $path=Get-ContextBackupPath $Directory $EndpointId $Purpose
    if (-not (Test-Path -LiteralPath $path)) { return }
    $record=Read-SetupJson $path
    if ($record.Schema -ne 1 -or $record.Kind -cne 'ContourContextRecovery' -or $record.EndpointId -ine $EndpointId -or
        $record.Purpose -cne $Purpose -or $record.State -notin @('Cleaning','Clean') -or
        ($record.OwnerId -ne '' -and $record.OwnerId -notmatch '^[0-9a-fA-F-]{36}\z')) { throw 'Invalid endpoint recovery backup.' }
    $keys=@(Get-ControlContextKeys $EndpointId)
    if ($record.Keys.Count -lt 1 -or $record.Keys.Count -gt 4 -or $record.Values.Count -gt 6) { throw 'Invalid endpoint recovery inventory.' }
    foreach ($key in $record.Keys) { if ($keys -notcontains $key.Path) { throw 'Invalid endpoint recovery key.' } }
    foreach ($entry in $record.Values) { Assert-RecoveryValue $keys $entry }
    return $record
}

function Assert-ContextMatchesBackup($Record,$Snapshot) {
    if ($null -eq $Snapshot) { return }
    if ($Record.State -eq 'Clean') { Throw-ContextConflict ('A new context appeared after recovery on '+$Record.EndpointId+'.') }
    foreach ($key in $Snapshot.Keys) {
        $prior=@($Record.Keys | Where-Object { $_.Path -ieq $key.Path -and $_.Security -ceq $key.Security })
        if ($prior.Count -ne 1) { Throw-ContextConflict ('Context ownership or permissions changed at '+$key.Path+'.') }
    }
    foreach ($entry in $Snapshot.Values) {
        $prior=@($Record.Values | Where-Object { $_.Path -ieq $entry.Path -and $_.Name -ieq $entry.Name })
        if ($prior.Count -ne 1 -or -not (Test-RawEqual $prior[0].Value $entry.Value)) {
            Throw-ContextConflict ('Context data changed at '+$entry.Path+' ['+$entry.Name+'].')
        }
    }
}

# Called only after the host has excluded a managed attachment, retained shared
# context, or pending transaction. A missing root can still have a pending backup.
function Get-ContextRepair($Store,[string]$EndpointId,[string]$Directory,[string]$Purpose) {
    $snapshot=Get-OrphanContextSnapshot $Store $EndpointId
    $record=Read-ContextBackup $Directory $EndpointId $Purpose
    if ($null -ne $record) { Assert-ContextMatchesBackup $record $snapshot;return $record }
    if ($null -eq $snapshot) { return }
    [pscustomobject]@{Schema=1;Kind='ContourContextRecovery';EndpointId=$EndpointId;Purpose=$Purpose;
        State='New';OwnerId='';Keys=$snapshot.Keys;Values=$snapshot.Values}
}

function Invoke-ContextRepair($Store,$Record,[string]$Directory,[scriptblock]$Checkpoint={param($Point)}) {
    $path=Get-ContextBackupPath $Directory $Record.EndpointId $Record.Purpose
    if ($Record.State -eq 'New') {
        $snapshot=Get-OrphanContextSnapshot $Store $Record.EndpointId
        if ($null -eq $snapshot -or $snapshot.Keys.Count -ne $Record.Keys.Count -or $snapshot.Values.Count -ne $Record.Values.Count) {
            Throw-ContextConflict 'The device context changed after inspection. Check the device again.'
        }
        Assert-ContextMatchesBackup $Record $snapshot
        $Record.State='Cleaning'
        Save-ContourJournal $Record $path -CreateNew
        $null=& $Checkpoint 'context-backed-up'
    }
    $snapshot=Get-OrphanContextSnapshot $Store $Record.EndpointId
    Assert-ContextMatchesBackup $Record $snapshot
    if ($null -ne $snapshot) {
        foreach ($entry in $snapshot.Values) {
            if (-not (Test-RawEqual ($Store.Read($entry.Path,$entry.Name)) $entry.Value)) {
                Throw-ContextConflict ('Context value changed during recovery: '+$entry.Name)
            }
            $Store.DeleteValue($entry.Path,$entry.Name)
            $null=& $Checkpoint 'context-value-removed'
        }
        foreach ($key in @($snapshot.Keys | Sort-Object { $_.Path.Length } -Descending)) {
            if (-not $Store.DeleteEmpty($key.Path)) { Throw-ContextConflict ('Context key still contains data: '+$key.Path) }
        }
    }
    if ($Store.Exists((Get-ControlContextKeys $Record.EndpointId)[0])) { throw 'The endpoint context is still present.' }
    if ($Record.State -ne 'Clean') {
        $Record.State='Clean';Save-ContourJournal $Record $path
        $null=& $Checkpoint 'context-cleaned'
    }
}

function Get-RecoveredProfile($Record) {
    if ($null -ne $Record) {
        foreach ($entry in $Record.Values) { if ($entry.Name -ieq ($script:ControlContextId+',4')) { return $entry.Value } }
    }
}
