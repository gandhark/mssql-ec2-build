#Requires -Version 5.1
<#
    MssqlAutomation.psm1
    Helper functions for the SQL Server re-install automation (Windows Server 2019, AWS License Included AMI).
    Imported by Invoke-MssqlSetup.ps1. Windows PowerShell 5.1 compatible, no external modules required
    (AWS Tools for PowerShell or the AWS CLI are used when present - both ship on AWS Windows AMIs).
#>


$script:Root     = Join-Path $env:ProgramData 'MssqlAutomation'
$script:LogDir   = Join-Path $script:Root 'logs'
$script:StateFile = Join-Path $script:Root 'state.json'
$script:LogFile  = $null

# ---------------------------------------------------------------------------------------------
# Logging / state
# ---------------------------------------------------------------------------------------------
function Initialize-AutomationLog {
    foreach ($d in @($script:Root, $script:LogDir)) {
        if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    }
    $script:LogFile = Join-Path $script:LogDir ("mssql-setup-{0}.log" -f (Get-Date -Format 'yyyyMMdd'))
    return $script:LogFile
}

function Write-Log {
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR', 'OK')][string]$Level = 'INFO'
    )
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    if ($script:LogFile) { Add-Content -Path $script:LogFile -Value $line -Encoding UTF8 }
    # Write-Host (not Write-Output) so log lines never leak into function return values.
    # SSM Run Command captures host output in the command output / CloudWatch.
    Write-Host $line
}

function Get-AutomationState {
    if (Test-Path $script:StateFile) {
        $obj = Get-Content $script:StateFile -Raw | ConvertFrom-Json
        return (ConvertTo-Hashtable $obj)
    }
    return @{ Stages = @{}; Data = @{} }
}

function Save-AutomationState {
    param([Parameter(Mandatory)][hashtable]$State)
    $State | ConvertTo-Json -Depth 10 | Set-Content -Path $script:StateFile -Encoding UTF8
}

function Complete-Stage {
    param([hashtable]$State, [string]$Name)
    $State.Stages[$Name] = (Get-Date).ToString('o')
    Save-AutomationState $State
    Write-Log "Stage '$Name' completed." 'OK'
}

function Test-StageDone {
    param([hashtable]$State, [string]$Name)
    return $State.Stages.ContainsKey($Name)
}

# ---------------------------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------------------------
function ConvertTo-Hashtable {
    param($InputObject)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        $h = @{}
        foreach ($k in $InputObject.Keys) { $h[$k] = ConvertTo-Hashtable $InputObject[$k] }
        return $h
    }
    if ($InputObject -is [System.Management.Automation.PSCustomObject]) {
        $h = @{}
        foreach ($p in $InputObject.PSObject.Properties) { $h[$p.Name] = ConvertTo-Hashtable $p.Value }
        return $h
    }
    if (($InputObject -is [System.Collections.IEnumerable]) -and -not ($InputObject -is [string])) {
        return , @($InputObject | ForEach-Object { ConvertTo-Hashtable $_ })
    }
    return $InputObject
}

function Merge-Hashtable {
    # Deep-merge $Override onto $Base. Arrays and scalars in $Override replace those in $Base.
    param([hashtable]$Base, [hashtable]$Override)
    $result = @{}
    foreach ($k in $Base.Keys) { $result[$k] = $Base[$k] }
    foreach ($k in $Override.Keys) {
        if ($result.ContainsKey($k) -and $result[$k] -is [hashtable] -and $Override[$k] -is [hashtable]) {
            $result[$k] = Merge-Hashtable $result[$k] $Override[$k]
        }
        else { $result[$k] = $Override[$k] }
    }
    return $result
}

function Read-AutomationConfig {
    param([Parameter(Mandatory)][string]$DefaultPath, [string]$OverridePath)
    $cfg = ConvertTo-Hashtable (Get-Content $DefaultPath -Raw | ConvertFrom-Json)
    if ($OverridePath -and (Test-Path $OverridePath)) {
        $ovr = ConvertTo-Hashtable (Get-Content $OverridePath -Raw | ConvertFrom-Json)
        $cfg = Merge-Hashtable $cfg $ovr
        Write-Log "Loaded instance config override: $OverridePath"
    }
    elseif ($OverridePath) {
        throw "Instance config file not found: $OverridePath"
    }
    return $cfg
}

# ---------------------------------------------------------------------------------------------
# Environment / reboot handling
# ---------------------------------------------------------------------------------------------
function Test-RunningUnderSsm {
    return [bool]$env:AWS_SSM_INSTANCE_ID
}

function Test-PendingReboot {
    $keys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
    )
    foreach ($k in $keys) { if (Test-Path $k) { return $true } }
    $pfro = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue
    if ($pfro -and $pfro.PendingFileRenameOperations) { return $true }
    $cn  = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ActiveComputerName').ComputerName
    $pcn = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ComputerName').ComputerName
    if ($cn -ne $pcn) { return $true }
    return $false
}

function Request-Reboot {
    <#
        Under SSM Run Command: exit code 3010 makes the SSM agent reboot the instance and re-run this step.
        Stand-alone: register a one-shot startup task that re-runs the script as SYSTEM, then restart.
    #>
    param([string]$Reason, [string]$ResumeCommand)
    Write-Log "Reboot required: $Reason" 'WARN'
    if (Test-RunningUnderSsm) {
        Write-Log 'Returning exit code 3010 so SSM reboots the instance and resumes this script.'
        exit 3010
    }
    if ($ResumeCommand) {
        $action  = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -Command `"$ResumeCommand`""
        $trigger = New-ScheduledTaskTrigger -AtStartup
        $princ   = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        Register-ScheduledTask -TaskName 'MssqlAutomationResume' -Action $action -Trigger $trigger -Principal $princ -Force | Out-Null
        Write-Log 'Registered startup task MssqlAutomationResume.'
    }
    Restart-Computer -Force
    exit 3010
}

function Remove-ResumeTask {
    if (Get-ScheduledTask -TaskName 'MssqlAutomationResume' -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName 'MssqlAutomationResume' -Confirm:$false
    }
}

function Wait-DomainJoin {
    param([int]$TimeoutMinutes = 90)
    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    while ($true) {
        $cs = Get-CimInstance Win32_ComputerSystem
        if ($cs.PartOfDomain) {
            $secure = $false
            try { $secure = Test-ComputerSecureChannel -ErrorAction Stop } catch { $secure = $false }
            if ($secure -and -not (Test-PendingReboot)) {
                Write-Log "Instance is joined to domain '$($cs.Domain)' and the secure channel is healthy." 'OK'
                return $cs.Domain
            }
            if (Test-PendingReboot) {
                Write-Log 'Domain joined but a reboot is pending (domain-join automation has not rebooted yet). Waiting...'
            }
            else { Write-Log 'Domain joined but secure channel not ready yet. Waiting...' }
        }
        else { Write-Log 'Waiting for the domain-join automation to finish...' }
        if ((Get-Date) -gt $deadline) { throw "Instance not domain-joined within $TimeoutMinutes minutes." }
        Start-Sleep -Seconds 60
    }
}

# ---------------------------------------------------------------------------------------------
# AWS helpers (IMDSv2, Secrets Manager, tags, S3) - AWS Tools for PowerShell first, CLI fallback
# ---------------------------------------------------------------------------------------------
function Get-ImdsValue {
    param([string]$Path)
    $token = Invoke-RestMethod -Method Put -Uri 'http://169.254.169.254/latest/api/token' `
        -Headers @{ 'X-aws-ec2-metadata-token-ttl-seconds' = '300' } -UseBasicParsing -TimeoutSec 5
    return Invoke-RestMethod -Uri "http://169.254.169.254/latest/$Path" -Headers @{ 'X-aws-ec2-metadata-token' = $token } -UseBasicParsing -TimeoutSec 5
}

function Get-InstanceIdentity {
    $doc = Get-ImdsValue 'dynamic/instance-identity/document'
    return @{ InstanceId = $doc.instanceId; Region = $doc.region; AccountId = $doc.accountId }
}

function Import-AwsTools {
    foreach ($m in @('AWS.Tools.SecretsManager', 'AWSPowerShell')) {
        if (Get-Module -ListAvailable -Name $m) { Import-Module $m -ErrorAction SilentlyContinue; return $true }
    }
    return $false
}

function Get-AwsCliPath {
    $cmd = Get-Command aws.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $p = 'C:\Program Files\Amazon\AWSCLIV2\aws.exe'
    if (Test-Path $p) { return $p }
    return $null
}

function Get-SecretJson {
    param([Parameter(Mandatory)][string]$SecretId, [Parameter(Mandatory)][string]$Region)
    $raw = $null
    if ((Import-AwsTools) -and (Get-Command Get-SECSecretValue -ErrorAction SilentlyContinue)) {
        $raw = (Get-SECSecretValue -SecretId $SecretId -Region $Region).SecretString
    }
    else {
        $aws = Get-AwsCliPath
        if (-not $aws) { throw 'Neither AWS Tools for PowerShell nor AWS CLI found - cannot read Secrets Manager.' }
        $raw = & $aws secretsmanager get-secret-value --secret-id $SecretId --region $Region --query SecretString --output text
        if ($LASTEXITCODE -ne 0) { throw "aws secretsmanager get-secret-value failed for $SecretId" }
    }
    return ($raw | ConvertFrom-Json)
}

function Get-AccountFromConfig {
    <#
        Returns @{ Name='DOMAIN\user'; Password=<plain or $null>; IsGmsa=<bool> }
        Secret format: {"username":"CORP\\svc_sql","password":"..."}
    #>
    param([string]$SecretId, [string]$Name, [string]$Region, [string]$Purpose)
    if ($SecretId) {
        $s = Get-SecretJson -SecretId $SecretId -Region $Region
        if (-not $s.username) { throw "Secret $SecretId has no 'username' key." }
        $isGmsa = $s.username.EndsWith('$')
        if (-not $isGmsa -and -not $s.password) { throw "Secret $SecretId has no 'password' key." }
        return @{ Name = $s.username; Password = $s.password; IsGmsa = $isGmsa }
    }
    if ($Name) {
        if (-not $Name.EndsWith('$')) { throw "$Purpose account '$Name' is not a gMSA; supply a secret id with the password." }
        return @{ Name = $Name; Password = $null; IsGmsa = $true }
    }
    throw "No $Purpose account configured (set ${Purpose}AccountSecretId or ${Purpose}AccountName)."
}

function Test-DomainCredential {
    param([hashtable]$Account)
    if ($Account.IsGmsa) {
        try {
            $ok = Test-ADServiceAccount -Identity ($Account.Name.Split('\')[-1].TrimEnd('$')) -ErrorAction Stop
            if (-not $ok) { throw "gMSA $($Account.Name) cannot be used on this computer (check PrincipalsAllowedToRetrieveManagedPassword)." }
        }
        catch [System.Management.Automation.CommandNotFoundException] {
            Write-Log 'ActiveDirectory module not present - skipping gMSA pre-check.' 'WARN'
        }
        return
    }
    Add-Type -AssemblyName System.DirectoryServices.AccountManagement
    $parts = $Account.Name.Split('\')
    if ($parts.Count -ne 2) { throw "Service account must be in DOMAIN\user format: $($Account.Name)" }
    $ctx = New-Object System.DirectoryServices.AccountManagement.PrincipalContext('Domain', $parts[0])
    try {
        if (-not $ctx.ValidateCredentials($parts[1], $Account.Password)) {
            throw "Credential validation against the domain failed for $($Account.Name)."
        }
    }
    finally { $ctx.Dispose() }
    Write-Log "Domain credentials validated for $($Account.Name)." 'OK'
}

function Set-InstanceStatusTag {
    param([string]$InstanceId, [string]$Region, [string]$Status)
    try {
        if ((Import-AwsTools) -and (Get-Command New-EC2Tag -ErrorAction SilentlyContinue)) {
            $tag = New-Object Amazon.EC2.Model.Tag('MssqlSetupStatus', $Status)
            New-EC2Tag -Resource $InstanceId -Tag $tag -Region $Region
        }
        elseif ($aws = Get-AwsCliPath) {
            & $aws ec2 create-tags --resources $InstanceId --tags "Key=MssqlSetupStatus,Value=$Status" --region $Region | Out-Null
        }
        Write-Log "Tagged instance MssqlSetupStatus=$Status"
    }
    catch { Write-Log "Could not tag instance: $($_.Exception.Message)" 'WARN' }
}

function Publish-Report {
    param([string]$Path, [string]$S3Uri, [string]$Region)
    if (-not $S3Uri) { return }
    try {
        $dest = ($S3Uri.TrimEnd('/')) + '/' + (Split-Path $Path -Leaf)
        $aws = Get-AwsCliPath
        if ($aws) {
            & $aws s3 cp $Path $dest --region $Region | Out-Null
        }
        elseif ((Import-AwsTools) -and (Get-Command Write-S3Object -ErrorAction SilentlyContinue)) {
            $u = $dest -replace '^s3://', ''
            $bucket = $u.Split('/')[0]; $key = $u.Substring($bucket.Length + 1)
            Write-S3Object -BucketName $bucket -Key $key -File $Path -Region $Region
        }
        Write-Log "Report uploaded to $dest"
    }
    catch { Write-Log "Report upload failed: $($_.Exception.Message)" 'WARN' }
}

# ---------------------------------------------------------------------------------------------
# Disks
# ---------------------------------------------------------------------------------------------
function Get-DiskForSpec {
    param([hashtable]$Spec)
    $disks = Get-Disk | Where-Object { $_.Number -ne 0 -and -not $_.IsBoot -and -not $_.IsSystem }
    if ($Spec.VolumeId) {
        $id = ($Spec.VolumeId -replace '-', '').ToLower()
        # Nitro NVMe EBS disks expose the volume id (without '-') as the serial number, e.g. vol0abc..._00000001.
        $d = $disks | Where-Object { $_.SerialNumber -and $_.SerialNumber.ToLower().Replace('-', '').StartsWith($id) }
        if ($d) { return @($d)[0] }
        # Xen instances: AWS PV driver puts the volume id in the adapter serial / location string
        $d = $disks | Where-Object { ($_.AdapterSerialNumber -and $_.AdapterSerialNumber.ToLower().Replace('-', '') -like "*$id*") }
        if ($d) { return @($d)[0] }
        Write-Log "No disk found with serial matching $($Spec.VolumeId); trying size match." 'WARN'
    }
    if ($Spec.SizeGB) {
        $sizeBytes = [int64]$Spec.SizeGB * 1GB
        $d = @($disks | Where-Object { $_.PartitionStyle -eq 'RAW' -and $_.Size -eq $sizeBytes })
        if ($d.Count -eq 1) { return $d[0] }
        if ($d.Count -gt 1) { throw "More than one RAW disk of $($Spec.SizeGB) GB - give distinct sizes or VolumeIds for drive $($Spec.Letter)." }
    }
    return $null
}

function Test-VolumeEmpty {
    param([string]$Letter)
    $items = Get-ChildItem "${Letter}:\" -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -notin @('System Volume Information', '$RECYCLE.BIN') }
    return (@($items).Count -eq 0)
}

function Initialize-SqlDisks {
    param([array]$Drives, [int]$AllocationUnitSizeKB = 64)
    $au = $AllocationUnitSizeKB * 1024

    # Free up any target letter used by a CD/DVD drive (EC2 occasionally maps one to D:).
    foreach ($spec in $Drives) {
        $cd = Get-CimInstance Win32_Volume -Filter "DriveLetter='$($spec.Letter):' AND DriveType=5" -ErrorAction SilentlyContinue
        if ($cd) {
            $free = [char[]]([int][char]'R'..[int][char]'Z') | Where-Object { -not (Test-Path "${_}:\") } | Select-Object -First 1
            Write-Log "Moving optical drive from $($spec.Letter): to ${free}:" 'WARN'
            $cd | Set-CimInstance -Property @{ DriveLetter = "${free}:" }
        }
    }

    foreach ($spec in $Drives) {
        $letter = $spec.Letter.TrimEnd(':')
        $vol = Get-Volume -DriveLetter $letter -ErrorAction SilentlyContinue
        $disk = Get-DiskForSpec $spec

        if ($vol -and $vol.DriveType -eq 'Fixed') {
            $part = Get-Partition -DriveLetter $letter
            if ($disk -and $part.DiskNumber -ne $disk.Number) {
                throw "Drive ${letter}: already exists on disk $($part.DiskNumber), but the EBS volume for it is disk $($disk.Number)."
            }
            if ($vol.AllocationUnitSize -ne $au -and (Test-VolumeEmpty $letter)) {
                Write-Log "Drive ${letter}: is empty and uses $($vol.AllocationUnitSize)-byte clusters - reformatting with $au." 'WARN'
                Format-Volume -DriveLetter $letter -FileSystem NTFS -AllocationUnitSize $au -NewFileSystemLabel $spec.Label -Confirm:$false -Force | Out-Null
            }
            elseif ($vol.FileSystemLabel -ne $spec.Label) {
                Set-Volume -DriveLetter $letter -NewFileSystemLabel $spec.Label
            }
            Write-Log "Drive ${letter}: present ($([math]::Round($vol.Size / 1GB)) GB, label $($spec.Label))." 'OK'
            continue
        }

        if (-not $disk) { throw "Cannot find the EBS disk for drive ${letter}: (VolumeId '$($spec.VolumeId)', SizeGB '$($spec.SizeGB)')." }

        if ($disk.IsOffline) { Set-Disk -Number $disk.Number -IsOffline $false }
        if ($disk.IsReadOnly) { Set-Disk -Number $disk.Number -IsReadOnly $false }
        $disk = Get-Disk -Number $disk.Number

        if ($disk.PartitionStyle -eq 'RAW') {
            Write-Log "Initializing disk $($disk.Number) as GPT for ${letter}:"
            Initialize-Disk -Number $disk.Number -PartitionStyle GPT -Confirm:$false
            New-Partition -DiskNumber $disk.Number -UseMaximumSize -DriveLetter $letter | Out-Null
            Format-Volume -DriveLetter $letter -FileSystem NTFS -AllocationUnitSize $au -NewFileSystemLabel $spec.Label -Confirm:$false | Out-Null
        }
        else {
            # Already initialized (e.g. by EC2Launch) under another letter - re-letter the data partition.
            $p = Get-Partition -DiskNumber $disk.Number | Where-Object { $_.Type -eq 'Basic' -or $_.Type -eq 'IFS' } |
                Sort-Object Size -Descending | Select-Object -First 1
            if (-not $p) { throw "Disk $($disk.Number) is initialized but has no data partition." }
            Write-Log "Disk $($disk.Number) already partitioned; assigning letter ${letter}:" 'WARN'
            if ($p.DriveLetter -and $p.DriveLetter -ne [char]0) {
                Set-Partition -DiskNumber $disk.Number -PartitionNumber $p.PartitionNumber -NewDriveLetter $letter
            }
            else { Add-PartitionAccessPath -DiskNumber $disk.Number -PartitionNumber $p.PartitionNumber -AccessPath "${letter}:\" }
            $v = Get-Volume -DriveLetter $letter
            if ($v.AllocationUnitSize -ne $au -and (Test-VolumeEmpty $letter)) {
                Format-Volume -DriveLetter $letter -FileSystem NTFS -AllocationUnitSize $au -NewFileSystemLabel $spec.Label -Confirm:$false -Force | Out-Null
            }
            else { Set-Volume -DriveLetter $letter -NewFileSystemLabel $spec.Label }
        }
        Write-Log "Drive ${letter}: ready ($($spec.Label))." 'OK'
    }
}

# ---------------------------------------------------------------------------------------------
# SQL Server setup media / discovery / setup.exe
# ---------------------------------------------------------------------------------------------
function Find-SetupMedia {
    param([string]$Path)
    $candidates = @()
    if ($Path -and $Path -ne 'auto') { $candidates += $Path }
    $candidates += @('C:\SQLServerSetup', 'C:\SQLServerSetup\SQLServer', 'C:\SQL2022', 'C:\SQL2019', 'C:\SQL2017', 'C:\Installers\SQLServer')
    foreach ($c in $candidates) {
        $exe = Join-Path $c 'setup.exe'
        if (Test-Path $exe) { return (Resolve-Path $exe).Path }
    }
    # Last resort: shallow search of C:\ for a SQL Server setup.exe
    $found = Get-ChildItem 'C:\' -Directory -ErrorAction SilentlyContinue |
        ForEach-Object { Join-Path $_.FullName 'setup.exe' } |
        Where-Object { (Test-Path $_) -and ((Get-Item $_).VersionInfo.ProductName -like '*SQL Server*') } |
        Select-Object -First 1
    if ($found) { return $found }
    throw 'SQL Server installation media (setup.exe) not found on the AMI. Set SetupMediaPath in the config.'
}

function Get-SetupVersion {
    param([string]$SetupExe)
    $vi = (Get-Item $SetupExe).VersionInfo
    $major = $vi.ProductMajorPart
    return @{ Major = $major; Folder = ('{0}0' -f $major); Version = $vi.ProductVersion }
}

function Get-InstalledInstanceInfo {
    param([string]$InstanceName)
    $map = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\Instance Names\SQL' -ErrorAction SilentlyContinue
    if (-not $map -or -not ($map.PSObject.Properties.Name -contains $InstanceName)) { return $null }
    $id = $map.$InstanceName
    $setup = Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\$id\Setup" -ErrorAction SilentlyContinue
    return @{
        InstanceId = $id
        SqlPath    = $setup.SQLPath
        DataRoot   = $setup.SQLDataRoot
        Edition    = $setup.Edition
        Version    = $setup.Version
    }
}

function Test-EditionMatch {
    <# 'Standard Edition (64-bit)' / 'Standard Edition' / 'Standard' all match an expected value of 'Standard'. #>
    param([string]$Actual, [string]$Expected)
    if (-not $Expected) { return $true }
    if (-not $Actual) { return $false }
    return $Actual.Trim().ToLower().StartsWith($Expected.Trim().ToLower())
}

function Get-SetupLogRoots {
    param([string]$VersionFolder)
    return @(
        "C:\Program Files\Microsoft SQL Server\$VersionFolder\Setup Bootstrap\Log",
        "D:\Program Files\Microsoft SQL Server\$VersionFolder\Setup Bootstrap\Log"
    ) | Where-Object { Test-Path $_ }
}

function Get-LatestSetupSummary {
    param([string]$VersionFolder)
    $f = Get-SetupLogRoots $VersionFolder | ForEach-Object { Get-ChildItem $_ -Filter 'Summary*.txt' -Recurse -ErrorAction SilentlyContinue } |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    return $f
}

$script:FeatureMap = @{
    'Database Engine Services'                         = 'SQLENGINE'
    'SQL Server Replication'                           = 'REPLICATION'
    'Full-Text and Semantic Extractions for Search'    = 'FULLTEXT'
    'Full-Text Search'                                 = 'FULLTEXT'
    'Data Quality Services'                            = 'DQ'
    'PolyBase Query Service for External Data'         = 'POLYBASE'
    'Analysis Services'                                = 'AS'
    'Client Tools Connectivity'                        = 'CONN'
    'Client Tools Backwards Compatibility'             = 'BC'
    'Client Tools SDK'                                 = 'SDK'
    'SQL Client Connectivity SDK'                      = 'SNAC_SDK'
    'Integration Services'                             = 'IS'
    'Master Data Services'                             = 'MDS'
    'Data Quality Client'                              = 'DQC'
    'Distributed Replay Controller'                    = 'DREPLAY_CTLR'
    'Distributed Replay Client'                        = 'DREPLAY_CLT'
    'LocalDB'                                          = 'LOCALDB'
}

function Invoke-SqlDiscovery {
    <#
        Runs setup.exe /ACTION=RunDiscovery and returns
        @{ InstanceFeatures=@('SQLENGINE',...); SharedFeatures=@('CONN',...); Edition='Standard'; Version='16.x' }
    #>
    param([string]$SetupExe, [string]$InstanceName, [string]$VersionFolder)
    $start = Get-Date
    Write-Log 'Running SQL Server setup discovery...'
    $p = Start-Process -FilePath $SetupExe -ArgumentList '/q /ACTION=RunDiscovery' -Wait -PassThru -WindowStyle Hidden
    if ($p.ExitCode -ne 0) { Write-Log "Discovery returned exit code $($p.ExitCode)" 'WARN' }

    $xml = Get-SetupLogRoots $VersionFolder |
        ForEach-Object { Get-ChildItem $_ -Filter 'SqlDiscoveryReport.xml' -Recurse -ErrorAction SilentlyContinue } |
        Where-Object { $_.LastWriteTime -ge $start.AddMinutes(-1) } |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $xml) { throw 'SqlDiscoveryReport.xml not produced by setup discovery.' }

    [xml]$doc = Get-Content $xml.FullName -Raw
    $inst = New-Object System.Collections.Generic.List[string]
    $shared = New-Object System.Collections.Generic.List[string]
    $edition = $null; $version = $null
    foreach ($n in $doc.ArrayOfDiscoveryInformation.DiscoveryInformation) {
        $code = $script:FeatureMap[$n.Feature]
        if (-not $code) { Write-Log "Discovery: feature '$($n.Feature)' has no setup code mapping - ignored." 'WARN'; continue }
        if ($n.Instance -eq $InstanceName) {
            if (-not $inst.Contains($code)) { $inst.Add($code) }
            if ($code -eq 'SQLENGINE') { $edition = $n.Edition; $version = $n.Version }
        }
        elseif ([string]::IsNullOrWhiteSpace($n.Instance)) {
            if (-not $shared.Contains($code)) { $shared.Add($code) }
        }
    }
    Write-Log ("Discovery: instance features [{0}], shared features [{1}], edition '{2}', version '{3}'" -f ($inst -join ','), ($shared -join ','), $edition, $version)
    return @{ InstanceFeatures = @($inst); SharedFeatures = @($shared); Edition = $edition; Version = $version }
}

function Invoke-SqlSetupExe {
    <#
        Runs setup.exe with the given argument list. Secrets in $SecretArgs are appended but masked in the log.
        Returns @{ ExitCode; RebootRequired }
    #>
    param(
        [string]$SetupExe,
        [string[]]$Arguments,
        [string[]]$SecretArgs = @(),
        [string]$VersionFolder,
        [string]$Description
    )
    $all = @($Arguments + $SecretArgs) -join ' '
    $masked = @($Arguments + ($SecretArgs | ForEach-Object { ($_ -split '=', 2)[0] + '=********' })) -join ' '
    Write-Log "$Description : setup.exe $masked"
    $p = Start-Process -FilePath $SetupExe -ArgumentList $all -Wait -PassThru -WindowStyle Hidden
    $code = $p.ExitCode
    $summary = Get-LatestSetupSummary $VersionFolder
    if ($summary) {
        Write-Log "Setup summary log: $($summary.FullName)"
        Get-Content $summary.FullName -TotalCount 40 | ForEach-Object { Write-Log "  | $_" }
    }
    if ($code -eq 0) { Write-Log "$Description succeeded." 'OK'; return @{ ExitCode = 0; RebootRequired = $false } }
    if ($code -eq 3010) { Write-Log "$Description succeeded; reboot required." 'OK'; return @{ ExitCode = 3010; RebootRequired = $true } }
    $hex = '0x{0:X8}' -f $code
    throw "$Description failed with exit code $code ($hex). See $(if ($summary) { $summary.FullName } else { 'Setup Bootstrap\Log' })"
}

# ---------------------------------------------------------------------------------------------
# T-SQL execution (System.Data.SqlClient - no SqlServer module needed)
# ---------------------------------------------------------------------------------------------
function Get-SqlServerName {
    param([string]$InstanceName)
    if ($InstanceName -eq 'MSSQLSERVER') { return '.' }
    return ".\$InstanceName"
}

function New-SqlConnection {
    param([string]$ServerInstance, [string]$Database = 'master')
    $cs = "Server=$ServerInstance;Database=$Database;Integrated Security=SSPI;Application Name=MssqlAutomation;Connect Timeout=30"
    $conn = New-Object System.Data.SqlClient.SqlConnection $cs
    $conn.add_InfoMessage([System.Data.SqlClient.SqlInfoMessageEventHandler] { param($s, $e) Write-Log "  sql> $($e.Message)" })
    $conn.Open()
    return $conn
}

function Invoke-TSqlBatch {
    param([System.Data.SqlClient.SqlConnection]$Connection, [string]$Query, [int]$TimeoutSeconds = 0)
    $cmd = $Connection.CreateCommand()
    $cmd.CommandText = $Query
    $cmd.CommandTimeout = $TimeoutSeconds
    $da = New-Object System.Data.SqlClient.SqlDataAdapter $cmd
    $ds = New-Object System.Data.DataSet
    [void]$da.Fill($ds)
    if ($ds.Tables.Count -gt 0) { return , $ds.Tables[0] }
    return $null
}

function Invoke-TSql {
    param(
        [Parameter(Mandatory)][string]$ServerInstance,
        [Parameter(Mandatory)][string]$Query,
        [string]$Database = 'master',
        [int]$TimeoutSeconds = 0
    )
    $conn = New-SqlConnection -ServerInstance $ServerInstance -Database $Database
    try { return (Invoke-TSqlBatch -Connection $conn -Query $Query -TimeoutSeconds $TimeoutSeconds) }
    finally { $conn.Close(); $conn.Dispose() }
}

function Invoke-TSqlFile {
    <# Executes a .sql file split on GO lines (one connection, so USE / #temp objects persist), after replacing {{Token}} placeholders. #>
    param([string]$ServerInstance, [string]$Path, [hashtable]$Tokens = @{})
    $text = Get-Content $Path -Raw
    foreach ($k in $Tokens.Keys) { $text = $text.Replace("{{$k}}", [string]$Tokens[$k]) }
    $left = [regex]::Matches($text, '\{\{[A-Za-z0-9_]+\}\}') | ForEach-Object { $_.Value } | Select-Object -Unique
    if ($left) { throw "Unresolved tokens in ${Path}: $($left -join ', ')" }
    $batches = @([regex]::Split($text, '(?im)^\s*GO\s*;?\s*$') | Where-Object { $_.Trim() })
    Write-Log "Executing $(Split-Path $Path -Leaf) ($($batches.Count) batches)"
    $conn = New-SqlConnection -ServerInstance $ServerInstance
    try {
        $i = 0
        foreach ($b in $batches) {
            $i++
            try { [void](Invoke-TSqlBatch -Connection $conn -Query $b) }
            catch { throw "$(Split-Path $Path -Leaf) batch $i failed: $($_.Exception.InnerException.Message) $($_.Exception.Message)" }
        }
    }
    finally { $conn.Close(); $conn.Dispose() }
}

function Wait-SqlReady {
    param([string]$ServerInstance, [int]$TimeoutSeconds = 300)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ($true) {
        try { [void](Invoke-TSql -ServerInstance $ServerInstance -Query 'SELECT 1'); return }
        catch {
            if ((Get-Date) -gt $deadline) { throw "SQL Server not reachable at $ServerInstance : $($_.Exception.Message)" }
            Start-Sleep -Seconds 10
        }
    }
}

Export-ModuleMember -Function *
