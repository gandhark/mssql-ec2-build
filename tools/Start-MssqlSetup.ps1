#Requires -Version 5.1
<#
.SYNOPSIS
    Manually (re)trigger the MssqlAutomation SSM document on an instance from an admin workstation and
    follow it until it finishes. Uses the AWS CLI v2 with your current credentials/profile.

.DESCRIPTION
    Normally Terraform's State Manager association runs the document automatically after provisioning.
    Use this to re-run it (e.g. -Mode ValidateOnly after a change) or to call it from another pipeline -
    for example as the last step of your existing domain-join automation.

.EXAMPLE
    .\Start-MssqlSetup.ps1 -InstanceId i-0abc123 -Region ap-south-1 -Bucket my-infra-artifacts-bucket
.EXAMPLE
    .\Start-MssqlSetup.ps1 -InstanceId i-0abc123 -Region ap-south-1 -Bucket my-infra-artifacts-bucket -Mode ValidateOnly
#>
param(
    [Parameter(Mandatory)][string]$InstanceId,
    [Parameter(Mandatory)][string]$Region,
    [Parameter(Mandatory)][string]$Bucket,
    [string]$Prefix = 'mssql-automation',
    [string]$DocumentName = 'mssql-automation-MssqlReinstall',
    [ValidateSet('Normal', 'ValidateOnly', 'Force')][string]$Mode = 'Normal',
    [string]$AwsProfile,
    [int]$PollSeconds = 30
)
$ErrorActionPreference = 'Stop'
$common = @('--region', $Region, '--output', 'json')
if ($AwsProfile) { $common += @("--profile", $AwsProfile) }

$extra = switch ($Mode) { 'ValidateOnly' { '-ValidateOnly' } 'Force' { '-Force' } default { '' } }
$params = @{
    PackageS3Url     = @("https://$Bucket.s3.$Region.amazonaws.com/$Prefix/package/")
    ConfigS3Url      = @("https://$Bucket.s3.$Region.amazonaws.com/$Prefix/instances/$InstanceId.json")
    ExtraArguments   = @($extra)
    ExecutionTimeout = @('21600')
}
$paramFile = New-TemporaryFile
$params | ConvertTo-Json -Compress | Set-Content $paramFile -Encoding ASCII

$send = aws ssm send-command @common --document-name $DocumentName --instance-ids $InstanceId `
    --parameters "file://$($paramFile.FullName)" `
    --output-s3-bucket-name $Bucket --output-s3-key-prefix "$Prefix/reports/ssm-output/$InstanceId" `
    --comment "MssqlAutomation $Mode" | ConvertFrom-Json
Remove-Item $paramFile -Force
$cmdId = $send.Command.CommandId
Write-Host "Command $cmdId sent to $InstanceId ($Mode). Polling every $PollSeconds s - reboots are expected."

do {
    Start-Sleep -Seconds $PollSeconds
    $inv = aws ssm get-command-invocation @common --command-id $cmdId --instance-id $InstanceId 2>$null | ConvertFrom-Json
    if ($inv) { Write-Host ("{0:HH:mm:ss}  {1} / {2}" -f (Get-Date), $inv.Status, $inv.StatusDetails) }
} while (-not $inv -or $inv.Status -in @('Pending', 'InProgress', 'Delayed'))

$tag = aws ec2 describe-tags @common --filters "Name=resource-id,Values=$InstanceId" "Name=key,Values=MssqlSetupStatus" | ConvertFrom-Json
Write-Host "SSM status: $($inv.Status). Instance tag MssqlSetupStatus = $($tag.Tags[0].Value)"
Write-Host "Report: s3://$Bucket/$Prefix/reports/$InstanceId/report-$InstanceId.json"
if ($inv.Status -ne 'Success') { exit 1 }
