#requires -version 5.1
# Runs the whole suite, or only the tests a change needs.
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\Run-Suite.ps1              -> everything
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\Run-Suite.ps1 <file> ...   -> related tests
# Related = the changed tests\Check-*.ps1 themselves; *.md needs none. Anything else runs
# everything: the UI tests load the app through MemoryClear.ps1, so a text search for the
# changed file under-counts (that is how a stale control count kept CI red from 2026-11-26).
[CmdletBinding(PositionalBinding=$false)]
param([int]$MaxParallel=4,[int]$TimeoutSeconds=300,[Parameter(ValueFromRemainingArguments=$true)][string[]]$Files)
$ErrorActionPreference='Stop'
$root=Split-Path $PSScriptRoot -Parent
Set-Location -LiteralPath $root
$logDir=Join-Path $root 'artifacts\tests\suite'
New-Item -ItemType Directory -Path $logDir -Force|Out-Null
# These take a product mutex (DiskOperation, DiskFixture, TaskRelease): one at a time, never side by side.
$serial=@('Check-DiskCrash','Check-DiskOperations','Check-DiskOperationUI','Check-DiskFixtureExecutor','Check-TempCleanup','Check-TempUI','Check-TaskRelease','Check-TaskUI')
# Asserts the real .data journals do not change while it reads them; other tests write there: runs last, alone.
$alone='Check-JournalHistory'
function PsJob {param([string]$Name,[string]$Script,[string]$Extra='');[pscustomobject]@{Name=$Name;Exe='powershell.exe';Args=('-NoProfile -STA -ExecutionPolicy Bypass -File "{0}" {1}'-f(Join-Path $root $Script),$Extra);Serial=($serial-contains$Name)}}
$all=@(Get-ChildItem -LiteralPath $PSScriptRoot -Filter 'Check-*.ps1'|ForEach-Object{PsJob $_.BaseName ('tests\'+$_.Name)})
$all+=PsJob 'Run-Tests' 'tests\Run-Tests.ps1'
$all+=PsJob 'Smoke' 'MemoryClear.ps1' '-SmokeTest'
foreach($n in 'check-plan','check-clean-data','check-memory-design','check-runtime-policies'){$all+=[pscustomobject]@{Name=$n;Exe='node';Args="plan/$n.mjs";Serial=$false}}
$jobs=$all
if($Files){
    $names=@();$full=$false
    foreach($f in $Files){$p=$f.Replace('/','\');if($p-match'(^|\\)tests\\(Check-[^\\]+)\.ps1$'-and(Test-Path -LiteralPath (Join-Path $PSScriptRoot ($Matches[2]+'.ps1')))){$names+=$Matches[2]}elseif($p-notmatch'\.md$'){$full=$true;Write-Output "FULL: $f is not a standalone test"}}
    if(-not$full){$jobs=@($all|Where-Object{$names-contains$_.Name})}
}
if(@($jobs).Count-eq0){Write-Output 'SUITE no related tests (documentation only)';exit 0}
$queue=New-Object 'System.Collections.Generic.List[object]';@($jobs|Sort-Object {$_.Name-eq$alone},{-not$_.Serial})|ForEach-Object{$queue.Add($_)}
$running=@();$failed=@();$clock=[Diagnostics.Stopwatch]::StartNew()
try{
    while($queue.Count-or$running.Count){
        while($running.Count-lt$MaxParallel){
            $busy=@($running|Where-Object{$_.Job.Serial}).Count-gt0
            $next=$queue|Where-Object{-not($busy-and$_.Serial)-and-not($_.Name-eq$alone-and$running.Count)}|Select-Object -First 1
            if(-not$next){break}
            [void]$queue.Remove($next);$log=Join-Path $logDir ($next.Name+'.txt')
            $p=Start-Process -FilePath $next.Exe -ArgumentList $next.Args -WorkingDirectory $root -NoNewWindow -PassThru -RedirectStandardOutput $log -RedirectStandardError ($log+'.err')
            $null=$p.Handle # keeps ExitCode readable on Windows PowerShell 5.1
            $running+=[pscustomobject]@{Job=$next;Process=$p;Watch=[Diagnostics.Stopwatch]::StartNew();Log=$log}
        }
        Start-Sleep -Milliseconds 200
        foreach($r in @($running)){
            $timedOut=$false
            if(-not$r.Process.HasExited){if($r.Watch.Elapsed.TotalSeconds-lt$TimeoutSeconds){continue};$timedOut=$true;$r.Process.Kill();$r.Process.WaitForExit()}
            $code=if($timedOut){'timeout'}else{$r.Process.ExitCode}
            $running=@($running|Where-Object{$_-ne$r})
            $ok=($code-is[int]-and$code-eq0);if(-not$ok){$failed+=$r}
            Write-Output ('{0} {1} exit={2} {3:n0}s'-f$(if($ok){'PASS'}else{'FAIL'}),$r.Job.Name,$code,$r.Watch.Elapsed.TotalSeconds)
        }
    }
}finally{foreach($r in $running){if(-not$r.Process.HasExited){$r.Process.Kill()}}}
foreach($r in $failed){Write-Output "---- $($r.Job.Name)";Get-Content -LiteralPath $r.Log,($r.Log+'.err') -Tail 25}
Write-Output ('SUITE passed={0} failed={1} {2:n0}s'-f(@($jobs).Count-$failed.Count),$failed.Count,$clock.Elapsed.TotalSeconds)
if($failed.Count){exit 1}
exit 0
