param([string]$Action,[string]$EndpointId)
$ErrorActionPreference='Stop'
if ($Action -ne 'Inspect') { throw 'This fixture supports inspection only.' }
[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false)
$report=@{endpoint=$EndpointId;state='available';reason='';detail='Ready';canInstall=$true;canRemove=$false}
$exitCode=0
switch ($EndpointId[-2]) {
    '1' { [Console]::Error.WriteLine('Native helper warning') }
    '2' {
        [Console]::Error.WriteLine('Native helper failed (0x80070005)')
        $report.state='blocked'
        $report.reason='inspection_failed'
        $report.detail='Cannot inspect this output.'
        $report.canRemove=$report.canUpdate=$report.canRecoverUpdate=$true
        $exitCode=7
    }
    '3' { [Console]::Error.WriteLine('Report generation failed'); 'bad json'; exit 8 }
    '4' { [Console]::Error.WriteLine('Script load failed'); exit 9 }
    '5' {
        # Split a UTF-8 character at the retention limit, then exceed the pipe capacity.
        [Console]::Error.Write(('d'*4095)+[char]0x20ac+('x'*70000))
    }
    '6' { 'x'*65537; exit 0 }
    '7' { $report.endpoint='another output' }
}
$report | ConvertTo-Json -Compress
exit $exitCode
