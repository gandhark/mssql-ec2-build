#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Re-installs SQL Server from the AWS License Included AMI media onto the standard drive layout
    (D: binaries, E: data files, I: transaction logs, F: backups), configures it, creates the backup
    Agent jobs, validates the result and reports status.

.DESCRIPTION
    Designed to run unattended through AWS Systems Manager Run Command / State Manager (as SYSTEM) once the
    instance has joined the domain. It is idempotent and reboot-aware: every stage is recorded in
    C:\ProgramData\MssqlAutomation\state.json, so the script can be re-run (or resumed after a reboot) safely.

    Stages:
      1. WaitDomain   - wait until the existing domain-join automation has finished (secure channel healthy)
      2. Disks        - online / initialise / format the EBS volumes as D:, E:, I:, F: (64 KB clusters)
      3. Accounts     - read the domain service account(s) from Secrets Manager and validate them against AD
      4. Discover     - record what the AMI shipped with (features, edition, version); stop here if the
                        edition is not the expected one (Web for nonprod, Standard for prod)
      5. Uninstall    - remove the pre-installed instance (and shared features) from C:, then reboot
      6. Install      - install SQL Server from the AMI media with D:/E:/I:/F: paths and domain service accounts
      7. PostConfig   - server settings (memory, MAXDOP, ...), firewall, optional SPNs
      8. Jobs         - backup Agent jobs (FULL / DIFF / LOG / cleanup) + any custom job scripts in sql\jobs
      9. Validate     - checks services, paths, file locations, jobs, a test backup to F:
     10. Lockdown     - optional removal of NT AUTHORITY\SYSTEM from sysadmin
    The result is written to a JSON report, tagged on the instance (MssqlSetupStatus) and optionally uploaded to S3.

.PARAMETER ConfigPath
    Per-instance config (rendered by Terraform). Overrides keys of config\sql-config.default.json.

.PARAMETER Force
    Forget recorded state and run every stage again. Does NOT uninstall an instance that is already on D:.

.PARAMETER ValidateOnly
    Only run the validation stage and produce a report.

.EXAMPLE
    .\Invoke-MssqlSetup.ps1 -ConfigPath C:\MssqlAutomation\config\sqlprod01.json
#>
[CmdletBinding()]
param(
    [string]$ConfigPath,
    [string]$DefaultConfigPath = (Join-Path $PSScriptRoot '..\config\sql-config.default.json'),
    [switch]$Force,
    [switch]$ValidateOnly
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Import-Module (Join-Path $PSScriptRoot 'MssqlAutomation.psm1') -Force -DisableNameChecking

$SqlDir = Join-Path $PSScriptRoot '..\sql'
$logFile = Initialize-AutomationLog
Write-Log '================ SQL Server re-install automation starting ================'
Write-Log "Log file: $logFile"

$state = Get-AutomationState
if ($Force) {
    Write-Log '-Force given: clearing recorded stages (discovery data is kept).' 'WARN'
    $state.Stages = @{}
    Save-AutomationState $state
}

$cfg = Read-AutomationConfig -DefaultPath $DefaultConfigPath -OverridePath $ConfigPath
$resumeCmd = "& '$PSCommandPath'" + $(if ($ConfigPath) { " -ConfigPath '$ConfigPath'" } else { '' })

try { $ident = Get-InstanceIdentity } catch { $ident = @{ InstanceId = $env:COMPUTERNAME; Region = $env:AWS_REGION; AccountId = '' } }
if (-not $ident.Region) { $ident.Region = 'us-east-1' }
Write-Log "Instance $($ident.InstanceId) in $($ident.Region), computer $env:COMPUTERNAME"

$instanceName = $cfg.InstanceName
$server = Get-SqlServerName $instanceName
$svcName = if ($instanceName -eq 'MSSQLSERVER') { 'MSSQLSERVER' } else { "MSSQL`$$instanceName" }
$agtName = if ($instanceName -eq 'MSSQLSERVER') { 'SQLSERVERAGENT' } else { "SQLAgent`$$instanceName" }
$targetDrive = $cfg.Paths.InstanceDir.Substring(0, 2).ToUpper()   # e.g. 'D:'

$report = [ordered]@{
    InstanceId   = $ident.InstanceId
    ComputerName = $env:COMPUTERNAME
    StartedAt    = (Get-Date).ToString('o')
    Status       = 'Running'
    Checks       = @()
    Error        = $null
    LogFile      = $logFile
}
if (-not $state.Data) { $state.Data = @{} }

# ---------------------------------------------------------------------------------------------
function Get-ServiceAccounts {
    $svc = Get-AccountFromConfig -SecretId $cfg.ServiceAccountSecretId -Name $cfg.ServiceAccountName -Region $ident.Region -Purpose 'Service'
    if ($cfg.AgentAccountSecretId -or $cfg.AgentAccountName) {
        $agt = Get-AccountFromConfig -SecretId $cfg.AgentAccountSecretId -Name $cfg.AgentAccountName -Region $ident.Region -Purpose 'Agent'
    }
    else { $agt = $svc }
    return @{ Sql = $svc; Agent = $agt }
}

function Get-TokenSet {
    $cpu = (Get-CimInstance Win32_ComputerSystem).NumberOfLogicalProcessors
    $ramMB = [int]((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1MB)

    $maxMem = [int]$cfg.MaxServerMemoryMB
    if ($maxMem -le 0) {
        # Leave the OS max(4 GB, 10%) - or 2 GB on small (< 16 GB) instances.
        $reserve = if ($ramMB -lt 16384) { 2048 } else { [math]::Max(4096, [int]($ramMB * 0.10)) }
        $maxMem = [math]::Max(1024, $ramMB - $reserve)
    }
    $maxDop = [int]$cfg.MaxDop
    if ($maxDop -le 0) { $maxDop = [math]::Min(8, $cpu) }

    $days = @{ Sunday = 1; Monday = 2; Tuesday = 4; Wednesday = 8; Thursday = 16; Friday = 32; Saturday = 64 }
    $b = $cfg.Backup
    $fullDaily = ($b.FullFrequency -eq 'Daily')
    $fullBit = $days[$b.FullDayOfWeek]
    if (-not $fullDaily -and -not $fullBit) { throw "Backup.FullDayOfWeek '$($b.FullDayOfWeek)' is invalid." }

    return @{
        InstanceName         = $instanceName
        BackupDir            = $cfg.Paths.BackupDir.TrimEnd('\')
        MaxServerMemoryMB    = $maxMem
        MaxDop               = $maxDop
        CostThreshold        = [int]$cfg.CostThresholdForParallelism
        ErrorLogCount        = [int]$cfg.ErrorLogCount
        JobOwner             = $b.JobOwner
        FullFreqType         = $(if ($fullDaily) { 4 } else { 8 })
        FullFreqInterval     = $(if ($fullDaily) { 1 } else { $fullBit })
        FullStartTime        = [int]$b.FullStartTime
        DiffEnabled          = $(if ($fullDaily) { 0 } else { 1 })
        DiffFreqInterval     = $(if ($fullDaily) { 127 } else { 127 - $fullBit })
        DiffStartTime        = [int]$b.DiffStartTime
        LogIntervalMinutes   = [int]$b.LogIntervalMinutes
        CleanupStartTime     = [int]$b.CleanupStartTime
        RetentionDaysFull    = [int]$b.RetentionDaysFull
        RetentionDaysDiff    = [int]$b.RetentionDaysDiff
        RetentionDaysLog     = [int]$b.RetentionDaysLog
    }
}

function Add-Check {
    param([string]$Name, [bool]$Passed, [string]$Detail)
    $report.Checks += [ordered]@{ Name = $Name; Passed = $Passed; Detail = $Detail }
    Write-Log ("CHECK {0,-40} {1}  {2}" -f $Name, $(if ($Passed) { 'PASS' } else { 'FAIL' }), $Detail) $(if ($Passed) { 'OK' } else { 'ERROR' })
}

function Test-PathUnder {
    param([string]$Path, [string]$Root)
    if (-not $Path) { return $false }
    return $Path.TrimEnd('\').ToLower().StartsWith($Root.TrimEnd('\').ToLower())
}

function Invoke-Validation {
    param([hashtable]$Accounts)
    $report.Checks = @()

    foreach ($d in $cfg.Drives) {
        $v = Get-Volume -DriveLetter $d.Letter -ErrorAction SilentlyContinue
        Add-Check "Drive $($d.Letter): present" ([bool]$v) $(if ($v) { "$($v.FileSystemLabel), $([math]::Round($v.Size/1GB)) GB, AU $($v.AllocationUnitSize)" } else { 'missing' })
    }

    foreach ($pair in @(@($svcName, $Accounts.Sql.Name, 'SQL Server service'), @($agtName, $Accounts.Agent.Name, 'SQL Agent service'))) {
        $s = Get-CimInstance Win32_Service -Filter "Name='$($pair[0])'" -ErrorAction SilentlyContinue
        if (-not $s) { Add-Check $pair[2] $false 'service not found'; continue }
        $ok = ($s.State -eq 'Running') -and ($s.StartMode -eq 'Auto') -and ($s.StartName -ieq $pair[1])
        Add-Check $pair[2] $ok "$($s.State), $($s.StartMode), runs as $($s.StartName)"
        if ($pair[0] -eq $svcName) {
            $exe = $s.PathName.Trim('"')
            Add-Check 'SQL binaries location' (Test-PathUnder $exe $cfg.Paths.InstanceDir) $exe
        }
    }

    $inst = Get-InstalledInstanceInfo $instanceName
    Add-Check 'Instance registered on target drive' ([bool]($inst -and (Test-PathUnder $inst.SqlPath $targetDrive))) $(if ($inst) { $inst.SqlPath } else { 'not installed' })

    try {
        $p = Invoke-TSql -ServerInstance $server -Query @"
DECLARE @bk nvarchar(4000);
EXEC master.dbo.xp_instance_regread N'HKEY_LOCAL_MACHINE', N'Software\Microsoft\MSSQLServer\MSSQLServer', N'BackupDirectory', @bk OUTPUT;
SELECT CAST(SERVERPROPERTY('InstanceDefaultDataPath') AS nvarchar(4000)) AS DataPath,
       CAST(SERVERPROPERTY('InstanceDefaultLogPath')  AS nvarchar(4000)) AS LogPath,
       @bk AS BackupPath,
       CAST(SERVERPROPERTY('Edition') AS nvarchar(200)) AS Edition,
       CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(50)) AS Version,
       CAST(SERVERPROPERTY('ProductLevel') AS nvarchar(50)) AS Level,
       CAST(SERVERPROPERTY('ProductUpdateLevel') AS nvarchar(50)) AS UpdateLevel,
       (SELECT CAST(value_in_use AS int) FROM sys.configurations WHERE name = 'max server memory (MB)') AS MaxMem;
"@
        $r = $p.Rows[0]
        $report.SqlEdition = $r.Edition
        $report.SqlVersion = "$($r.Version) $($r.Level) $($r.UpdateLevel)".Trim()
        Add-Check 'Default data path'   (Test-PathUnder $r.DataPath   $cfg.Paths.UserDataDir) $r.DataPath
        Add-Check 'Default log path'    (Test-PathUnder $r.LogPath    $cfg.Paths.UserLogDir)  $r.LogPath
        Add-Check 'Default backup path' (Test-PathUnder $r.BackupPath $cfg.Paths.BackupDir)   $r.BackupPath
        Add-Check 'max server memory configured' ($r.MaxMem -lt 2147483647) "$($r.MaxMem) MB"

        if ($cfg.ExpectedEdition) {
            Add-Check 'Edition matches environment' (Test-EditionMatch -Actual $r.Edition -Expected $cfg.ExpectedEdition) "expected: $($cfg.ExpectedEdition) / now: $($r.Edition)"
        }
        Add-Check 'SQL Server 2022 (16.x)' ([string]$r.Version).StartsWith('16.') $r.Version
        if ($state.Data.Discovery -and $state.Data.Discovery.Edition) {
            $orig = ($state.Data.Discovery.Edition -split ' ')[0]
            Add-Check 'Edition matches AMI edition' ($r.Edition -like "$orig*") "AMI: $($state.Data.Discovery.Edition) / now: $($r.Edition)"
        }

        $files = Invoke-TSql -ServerInstance $server -Query "SELECT DB_NAME(database_id) AS db, type_desc, physical_name FROM sys.master_files WHERE database_id IN (1,2,3,4)"
        foreach ($f in $files.Rows) {
            if ($f.db -eq 'tempdb') {
                $root = if ($f.type_desc -eq 'LOG') { $cfg.Paths.TempDbLogDir } else { $cfg.Paths.TempDbDataDir }
            }
            else { $root = $cfg.Paths.SystemDataDir }
            Add-Check "File $($f.db) $($f.type_desc)" (Test-PathUnder $f.physical_name $root) $f.physical_name
        }

        $jobs = Invoke-TSql -ServerInstance $server -Database msdb -Query @"
SELECT j.name, j.enabled, COUNT(js.schedule_id) AS schedules
FROM dbo.sysjobs j LEFT JOIN dbo.sysjobschedules js ON js.job_id = j.job_id
WHERE j.name LIKE N'DBA - Backup -%' GROUP BY j.name, j.enabled
"@
        $expected = @('DBA - Backup - FULL', 'DBA - Backup - LOG', 'DBA - Backup - Cleanup')
        if ($cfg.Backup.FullFrequency -ne 'Daily') { $expected += 'DBA - Backup - DIFF' }
        foreach ($e in $expected) {
            $row = @($jobs.Rows | Where-Object { $_.name -eq $e })
            $ok = ($row.Count -eq 1) -and ($row[0].enabled -eq 1) -and ($row[0].schedules -ge 1)
            Add-Check "Agent job '$e'" $ok $(if ($row.Count) { "enabled=$($row[0].enabled), schedules=$($row[0].schedules)" } else { 'missing' })
        }

        foreach ($a in @($cfg.SysAdminAccounts)) {
            if (-not $a) { continue }
            $l = Invoke-TSql -ServerInstance $server -Query "SELECT IS_SRVROLEMEMBER('sysadmin', N'$($a.Replace("'", "''"))') AS m, SUSER_ID(N'$($a.Replace("'", "''"))') AS id"
            Add-Check "sysadmin: $a" ([bool]($l.Rows[0].id -isnot [DBNull])) 'login present'
        }

        # Let the seeding FULL job (started by 10-backup-jobs.sql) finish before the test backup.
        for ($i = 0; $i -lt 60; $i++) {
            $running = Invoke-TSql -ServerInstance $server -Database msdb -Query @"
SELECT COUNT(*) AS n FROM dbo.sysjobactivity ja JOIN dbo.sysjobs j ON j.job_id = ja.job_id
WHERE ja.session_id = (SELECT MAX(session_id) FROM dbo.syssessions)
  AND ja.start_execution_date IS NOT NULL AND ja.stop_execution_date IS NULL AND j.name LIKE N'DBA - Backup -%'
"@
            if ($running.Rows[0].n -eq 0) { break }
            Start-Sleep -Seconds 10
        }
        $lastFull = Invoke-TSql -ServerInstance $server -Database msdb -Query @"
SELECT TOP (1) h.run_status FROM dbo.sysjobhistory h JOIN dbo.sysjobs j ON j.job_id = h.job_id
WHERE j.name = N'DBA - Backup - FULL' AND h.step_id = 0 ORDER BY h.instance_id DESC
"@
        if ($lastFull -and $lastFull.Rows.Count) {
            Add-Check 'Initial FULL backup job run' ($lastFull.Rows[0].run_status -eq 1) "run_status=$($lastFull.Rows[0].run_status) (1 = succeeded)"
        }

        $testDir = Join-Path $cfg.Paths.BackupDir 'Validation'
        New-Item -ItemType Directory -Path $testDir -Force | Out-Null
        $bak = Join-Path $testDir ("master_validation_{0}.bak" -f (Get-Date -Format 'yyyyMMddHHmmss'))
        [void](Invoke-TSql -ServerInstance $server -Query "BACKUP DATABASE [master] TO DISK = N'$bak' WITH COPY_ONLY, CHECKSUM, INIT; RESTORE VERIFYONLY FROM DISK = N'$bak' WITH CHECKSUM;")
        Add-Check 'Test backup to backup drive' (Test-Path $bak) $bak
        Remove-Item $bak -Force -ErrorAction SilentlyContinue
    }
    catch {
        Add-Check 'SQL connectivity / queries' $false $_.Exception.Message
    }
    return (@($report.Checks | Where-Object { -not $_.Passed }).Count -eq 0)
}

# =============================================================================================
try {
    if ($ValidateOnly) {
        $acc = Get-ServiceAccounts
        $passed = Invoke-Validation -Accounts $acc
        $report.Status = if ($passed) { 'Success' } else { 'ValidationFailed' }
    }
    elseif ((Test-StageDone $state 'Lockdown') -and -not $Force) {
        Write-Log 'All stages already completed on this instance - nothing to do. Use -Force or -ValidateOnly to re-run.' 'OK'
        $report.Status = 'Success'
        $report.Note = 'Already completed'
    }
    else {

    # 1 ---------------------------------------------------------------------------------------
    if (-not (Test-StageDone $state 'WaitDomain')) {
        $state.Data.Domain = Wait-DomainJoin -TimeoutMinutes ([int]$cfg.DomainJoinTimeoutMinutes)
        Complete-Stage $state 'WaitDomain'
    }

    # 2 ---------------------------------------------------------------------------------------
    if (-not (Test-StageDone $state 'Disks')) {
        Initialize-SqlDisks -Drives $cfg.Drives -AllocationUnitSizeKB ([int]$cfg.AllocationUnitSizeKB)
        foreach ($k in @('UserDataDir', 'UserLogDir', 'TempDbDataDir', 'TempDbLogDir', 'BackupDir', 'SystemDataDir')) {
            New-Item -ItemType Directory -Path $cfg.Paths[$k] -Force | Out-Null
        }
        foreach ($sub in @('FULL', 'DIFF', 'LOG')) { New-Item -ItemType Directory -Path (Join-Path $cfg.Paths.BackupDir $sub) -Force | Out-Null }
        Complete-Stage $state 'Disks'
    }

    # 3 ---------------------------------------------------------------------------------------
    $accounts = Get-ServiceAccounts     # read every run - passwords are never written to disk
    if (-not (Test-StageDone $state 'Accounts')) {
        Test-DomainCredential $accounts.Sql
        if ($accounts.Agent.Name -ne $accounts.Sql.Name) { Test-DomainCredential $accounts.Agent }
        Complete-Stage $state 'Accounts'
    }

    $setupExe = Find-SetupMedia $cfg.SetupMediaPath
    $ver = Get-SetupVersion $setupExe
    Write-Log "Setup media: $setupExe (SQL Server major version $($ver.Major), $($ver.Version))"
    $report.SetupMedia = $setupExe

    # 4 ---------------------------------------------------------------------------------------
    if (-not (Test-StageDone $state 'Discover')) {
        $inst = Get-InstalledInstanceInfo $instanceName
        if ($inst -and (Test-PathUnder $inst.SqlPath $targetDrive)) {
            Write-Log "Instance $instanceName is already installed on $targetDrive ($($inst.SqlPath)) - skipping uninstall/install." 'WARN'
            $state.Data.Discovery = @{ InstanceFeatures = @(); SharedFeatures = @(); Edition = $inst.Edition; Version = $inst.Version }
            Complete-Stage $state 'Discover'; Complete-Stage $state 'Uninstall'; Complete-Stage $state 'Install'
        }
        else {
            if ($inst) { Write-Log "Found pre-installed instance $instanceName at $($inst.SqlPath) ($($inst.Edition) $($inst.Version))." }
            else { Write-Log "No existing instance named $instanceName found." 'WARN' }
            $state.Data.Discovery = Invoke-SqlDiscovery -SetupExe $setupExe -InstanceName $instanceName -VersionFolder $ver.Folder
            if (-not $state.Data.Discovery.Edition -and $inst) { $state.Data.Discovery.Edition = $inst.Edition }
            Complete-Stage $state 'Discover'
        }
    }
    $disc = $state.Data.Discovery

    # Edition guard: the License Included edition comes from the AMI media, so a wrong AMI cannot be fixed
    # by re-installing. Stop before anything is uninstalled.
    if ($cfg.ExpectedEdition -and -not (Test-StageDone $state 'Uninstall')) {
        if ($disc.Edition) {
            if (-not (Test-EditionMatch -Actual $disc.Edition -Expected $cfg.ExpectedEdition)) {
                throw "The AMI's SQL Server edition is '$($disc.Edition)' but this environment expects '$($cfg.ExpectedEdition)'. Launch the instance from the SQL Server 2022 $($cfg.ExpectedEdition) License Included AMI. Nothing has been uninstalled."
            }
            Write-Log "Edition check passed: AMI edition '$($disc.Edition)' matches expected '$($cfg.ExpectedEdition)'." 'OK'
        }
        else { Write-Log "Could not determine the AMI's edition; it will be checked against '$($cfg.ExpectedEdition)' after the install." 'WARN' }
    }

    # 5 ---------------------------------------------------------------------------------------
    if (-not (Test-StageDone $state 'Uninstall')) {
        if (Test-PendingReboot) { Request-Reboot -Reason 'pending reboot before uninstall' -ResumeCommand $resumeCmd }

        if (Get-InstalledInstanceInfo $instanceName) {
            $f = @($disc.InstanceFeatures)
            if ($f.Count -eq 0) { $f = @('SQLENGINE', 'REPLICATION', 'FULLTEXT') }
            Write-Log "Stopping SQL services before uninstall."
            Get-Service -Name $agtName, $svcName -ErrorAction SilentlyContinue | Stop-Service -Force -ErrorAction SilentlyContinue
            [void](Invoke-SqlSetupExe -SetupExe $setupExe -VersionFolder $ver.Folder -Description 'Uninstall instance features' -Arguments @(
                    '/Q', '/ACTION=Uninstall', "/FEATURES=$($f -join ',')", "/INSTANCENAME=$instanceName"))
        }
        $sf = @($disc.SharedFeatures)
        if ($sf.Count -gt 0) {
            # Shared features must go too, otherwise setup refuses to move INSTALLSHAREDDIR off C:.
            try {
                [void](Invoke-SqlSetupExe -SetupExe $setupExe -VersionFolder $ver.Folder -Description 'Uninstall shared features' -Arguments @(
                        '/Q', '/ACTION=Uninstall', "/FEATURES=$($sf -join ',')"))
            }
            catch { Write-Log "Shared feature uninstall reported an error (continuing): $($_.Exception.Message)" 'WARN' }
        }
        Complete-Stage $state 'Uninstall'
        Request-Reboot -Reason 'clean reboot after uninstall' -ResumeCommand $resumeCmd
    }

    # 6 ---------------------------------------------------------------------------------------
    if (-not (Test-StageDone $state 'Install')) {
        if (Test-PendingReboot) { Request-Reboot -Reason 'pending reboot before install' -ResumeCommand $resumeCmd }

        $features = if ($cfg.Features -and $cfg.Features -ne 'auto') { @($cfg.Features -split ',') } else { @($disc.InstanceFeatures) }
        $features = @($features | Where-Object { $_ -and $_ -ne 'AS' })
        if ($features.Count -eq 0) { $features = @('SQLENGINE', 'REPLICATION', 'FULLTEXT') }
        if (@($disc.InstanceFeatures) -contains 'AS') { Write-Log 'Analysis Services was on the AMI but is not re-installed by this automation.' 'WARN' }
        $shared = if ($cfg.SharedFeatures -and $cfg.SharedFeatures -ne 'auto') { @($cfg.SharedFeatures -split ',') } else { @($disc.SharedFeatures) }
        $allFeatures = @($features + $shared | Where-Object { $_ } | Select-Object -Unique)

        $sysadmins = @($cfg.SysAdminAccounts | Where-Object { $_ }) + @([Security.Principal.WindowsIdentity]::GetCurrent().Name)
        $sysadmins = $sysadmins | Select-Object -Unique
        $P = $cfg.Paths

        $setupArgs = @(
            '/Q', '/ACTION=Install', '/IACCEPTSQLSERVERLICENSETERMS',
            "/FEATURES=$($allFeatures -join ',')",
            "/INSTANCENAME=$instanceName", "/INSTANCEID=$instanceName",
            "/INSTANCEDIR=`"$($P.InstanceDir)`"",
            "/INSTALLSQLDATADIR=`"$($P.SystemDataDir)`"",
            "/SQLUSERDBDIR=`"$($P.UserDataDir)`"",
            "/SQLUSERDBLOGDIR=`"$($P.UserLogDir)`"",
            "/SQLTEMPDBDIR=`"$($P.TempDbDataDir)`"",
            "/SQLTEMPDBLOGDIR=`"$($P.TempDbLogDir)`"",
            "/SQLBACKUPDIR=`"$($P.BackupDir)`"",
            "/SQLSVCACCOUNT=`"$($accounts.Sql.Name)`"", '/SQLSVCSTARTUPTYPE=Automatic',
            "/AGTSVCACCOUNT=`"$($accounts.Agent.Name)`"", '/AGTSVCSTARTUPTYPE=Automatic',
            '/BROWSERSVCSTARTUPTYPE=Disabled',
            "/SQLCOLLATION=$($cfg.Collation)",
            '/TCPENABLED=1', '/NPENABLED=0',
            ('/SQLSYSADMINACCOUNTS=' + (($sysadmins | ForEach-Object { "`"$_`"" }) -join ' '))
        )

        # INSTALLSHAREDDIR can only be set when no shared components remain on C:.
        $sharedLeft = Get-ChildItem "C:\Program Files\Microsoft SQL Server\$($ver.Folder)\Shared" -Filter '*.dll' -ErrorAction SilentlyContinue
        if ($sharedLeft) {
            Write-Log "Shared SQL components still present on C: - INSTALLSHAREDDIR left at its existing location." 'WARN'
        }
        else {
            $setupArgs += "/INSTALLSHAREDDIR=`"$($P.SharedDir)`""
            $setupArgs += "/INSTALLSHAREDWOWDIR=`"$($P.SharedWowDir)`""
        }

        if ($ver.Major -ge 13) {
            $tdbCount = [int]$cfg.TempDbFileCount
            if ($tdbCount -le 0) { $tdbCount = [math]::Min(8, (Get-CimInstance Win32_ComputerSystem).NumberOfLogicalProcessors) }
            $setupArgs += @('/SQLSVCINSTANTFILEINIT=True',
                "/SQLTEMPDBFILECOUNT=$tdbCount", "/SQLTEMPDBFILESIZE=$($cfg.TempDbFileSizeMB)", "/SQLTEMPDBFILEGROWTH=$($cfg.TempDbFileGrowthMB)",
                "/SQLTEMPDBLOGFILESIZE=$($cfg.TempDbLogFileSizeMB)", "/SQLTEMPDBLOGFILEGROWTH=$($cfg.TempDbFileGrowthMB)")
        }
        if ($ver.Major -ge 14) { $setupArgs += '/SUPPRESSPRIVACYSTATEMENTNOTICE' }

        if ($cfg.UpdateSourcePath) { $setupArgs += @('/UPDATEENABLED=True', "/UPDATESOURCE=`"$($cfg.UpdateSourcePath)`"") }
        else { $setupArgs += '/UPDATEENABLED=False' }

        $secret = @()
        if (-not $accounts.Sql.IsGmsa)   { $secret += "/SQLSVCPASSWORD=`"$($accounts.Sql.Password)`"" }
        if (-not $accounts.Agent.IsGmsa) { $secret += "/AGTSVCPASSWORD=`"$($accounts.Agent.Password)`"" }
        if ($cfg.SaPasswordSecretId) {
            $sa = Get-SecretJson -SecretId $cfg.SaPasswordSecretId -Region $ident.Region
            $setupArgs += '/SECURITYMODE=SQL'
            $secret += "/SAPWD=`"$($sa.password)`""
        }

        $res = Invoke-SqlSetupExe -SetupExe $setupExe -VersionFolder $ver.Folder -Description 'Install SQL Server' -Arguments $setupArgs -SecretArgs $secret
        Complete-Stage $state 'Install'
        if ($res.RebootRequired) { Request-Reboot -Reason 'SQL Server setup requested a reboot' -ResumeCommand $resumeCmd }
    }

    # 7 ---------------------------------------------------------------------------------------
    $tokens = Get-TokenSet
    if (-not (Test-StageDone $state 'PostConfig')) {
        Start-Service $svcName -ErrorAction SilentlyContinue
        Wait-SqlReady -ServerInstance $server
        Invoke-TSqlFile -ServerInstance $server -Path (Join-Path $SqlDir '00-server-config.sql') -Tokens $tokens

        if ($cfg.OpenFirewall -and -not (Get-NetFirewallRule -Name 'MSSQL-TCP-In' -ErrorAction SilentlyContinue)) {
            New-NetFirewallRule -Name 'MSSQL-TCP-In' -DisplayName "SQL Server ($instanceName) TCP $($cfg.TcpPort)" -Direction Inbound `
                -Protocol TCP -LocalPort ([int]$cfg.TcpPort) -Action Allow -Profile Domain | Out-Null
            Write-Log "Firewall rule opened for TCP $($cfg.TcpPort) (Domain profile)."
        }

        if ($cfg.RegisterSpn -and -not $accounts.Sql.IsGmsa) {
            $fqdn = "$env:COMPUTERNAME.$($state.Data.Domain)"
            foreach ($spn in @("MSSQLSvc/${fqdn}:$($cfg.TcpPort)", "MSSQLSvc/$fqdn")) {
                $out = & setspn.exe -S $spn $accounts.Sql.Name 2>&1
                if ($LASTEXITCODE -ne 0) { Write-Log "setspn failed for $spn (needs SPN write rights): $out" 'WARN' } else { Write-Log "SPN registered: $spn" }
            }
        }

        Get-Service $agtName | Set-Service -StartupType Automatic
        Start-Service $agtName
        Complete-Stage $state 'PostConfig'
    }

    # 8 ---------------------------------------------------------------------------------------
    if (-not (Test-StageDone $state 'Jobs')) {
        Wait-SqlReady -ServerInstance $server
        Invoke-TSqlFile -ServerInstance $server -Path (Join-Path $SqlDir '10-backup-jobs.sql') -Tokens $tokens
        $custom = Get-ChildItem (Join-Path $SqlDir 'jobs') -Filter '*.sql' -ErrorAction SilentlyContinue | Sort-Object Name
        foreach ($c in $custom) { Invoke-TSqlFile -ServerInstance $server -Path $c.FullName -Tokens $tokens }
        Complete-Stage $state 'Jobs'
    }

    # 9 ---------------------------------------------------------------------------------------
    $passed = Invoke-Validation -Accounts $accounts
    if (-not $passed) { throw 'Validation failed - see the checks in the report.' }
    Complete-Stage $state 'Validate'

    # 10 --------------------------------------------------------------------------------------
    if (-not $cfg.KeepSystemAsSysAdmin -and ([Security.Principal.WindowsIdentity]::GetCurrent().IsSystem)) {
        [void](Invoke-TSql -ServerInstance $server -Query "IF IS_SRVROLEMEMBER('sysadmin', N'NT AUTHORITY\SYSTEM') = 1 ALTER SERVER ROLE [sysadmin] DROP MEMBER [NT AUTHORITY\SYSTEM];")
        Write-Log 'Removed NT AUTHORITY\SYSTEM from sysadmin.'
    }
    Complete-Stage $state 'Lockdown'
    Remove-ResumeTask
    $report.Status = 'Success'
    }   # end main branch
}
catch {
    $report.Status = 'Failed'
    $report.Error = $_.Exception.Message
    Write-Log "FAILED: $($_.Exception.Message)" 'ERROR'
    Write-Log $_.ScriptStackTrace 'ERROR'
}
finally {
    if ($report.Status -ne 'Running') {
        $report.FinishedAt = (Get-Date).ToString('o')
        $report.Stages = $state.Stages
        $reportPath = Join-Path $env:ProgramData ("MssqlAutomation\report-{0}.json" -f $ident.InstanceId)
        $report | ConvertTo-Json -Depth 6 | Set-Content -Path $reportPath -Encoding UTF8
        Write-Log "Report written to $reportPath"
        if ($cfg.Report.TagInstance) { Set-InstanceStatusTag -InstanceId $ident.InstanceId -Region $ident.Region -Status $report.Status }
        Publish-Report -Path $reportPath -S3Uri $cfg.Report.S3Uri -Region $ident.Region
        Write-Log "================ Finished with status: $($report.Status) ================"
    }
}

if ($report.Status -eq 'Success') { exit 0 } else { exit 1 }
