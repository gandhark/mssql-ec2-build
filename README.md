# MssqlAutomation – SQL Server 2022 re-install on AWS EC2 (License Included AMI: Web for nonprod, Standard for prod)

Removes the manual RDP work after provisioning. Terraform builds the instance and its EBS volumes; once the
instance has joined the domain, an SSM document uninstalls the AMI's SQL Server from `C:`, re-installs it
from the AMI's own media on the standard drive layout with the domain service account, configures it,
creates the backup Agent jobs, validates everything and reports the result.

| Drive | Purpose | Set by |
|---|---|---|
| C: | Windows OS | AMI |
| D: | SQL Server program files, shared features, installation binaries | `INSTANCEDIR`, `INSTALLSHAREDDIR` |
| E: | Data files: system databases, user databases (`E:\MSSQL\Data`), tempdb data (`E:\MSSQL\TempDB`) | `INSTALLSQLDATADIR`, `SQLUSERDBDIR`, `SQLTEMPDBDIR` |
| I: | Transaction logs (user DBs + tempdb log) | `SQLUSERDBLOGDIR`, `SQLTEMPDBLOGDIR` |
| F: | Backups – full, differential + transaction log ("incremental") | `SQLBACKUPDIR` + Agent jobs |

All paths live in `config/sql-config.default.json` and can be overridden per instance. To give tempdb its
own volume, add e.g. `T = {...}` to `volumes` and override `Paths.TempDbDataDir` in `sql_config_overrides`.

**Editions (SQL Server 2022, License Included):** nonprod = **Web**, prod = **Standard**. The example picks
the matching AMI from `environment`. The module passes `sql_edition`, and the script refuses to uninstall
anything if the AMI's edition is different, because the edition comes from the AMI media and a re-install
cannot change it. After the install, the edition is checked again.

## How it fits together

```
terraform apply
 ├─ mssql-automation-shared   (once per account/region)
 │    S3: package/ (scripts, sql, config) · SSM Command document · IAM policy for instances
 └─ per instance
      aws_instance (LI AMI) ──► your domain-join automation
      mssql-instance module (depends_on domain join)
        EBS D/E/I/F + attachments · instances/<id>.json in S3 · SSM association (runs once)
                    │
                    ▼  SSM agent on the instance (runs as SYSTEM, no RDP)
      Invoke-MssqlSetup.ps1 – staged, idempotent, reboot-aware
        1 WaitDomain   wait for domain join: PartOfDomain + healthy secure channel + no pending reboot
        2 Disks        online/GPT/NTFS 64 KB, letters D: E: I: F: (matched by EBS volume id)
        3 Accounts     service account from Secrets Manager (or gMSA), validated against AD
        4 Discover     setup.exe /ACTION=RunDiscovery – records features + edition of the AMI install;
                       stops (nothing uninstalled) if the edition is not the expected Web/Standard
        5 Uninstall    instance + shared features from C:  → reboot (exit 3010, SSM resumes)
        6 Install      setup.exe from the AMI media (keeps the License Included edition/PID)
        7 PostConfig   memory, MAXDOP, cost threshold, compression/checksum defaults, firewall, SPN
        8 Jobs         DBA - Backup - FULL / DIFF / LOG / Cleanup  + sql/jobs/*.sql
        9 Validate     services, accounts, binary/data/log/backup paths, system & tempdb files,
                       edition = expected, version 16.x, jobs, sysadmins, a COPY_ONLY test backup + VERIFYONLY on F:
       10 Lockdown     optionally removes NT AUTHORITY\SYSTEM from sysadmin
        → report JSON (local + S3), instance tag MssqlSetupStatus=Success|Failed, SSM exit code
```

## Repository layout

```
config/sql-config.default.json         standard build (paths, features, tempdb, memory, backup schedule)
scripts/Invoke-MssqlSetup.ps1          orchestrator (run by SSM, or by hand on the box)
scripts/MssqlAutomation.psm1           helpers: disks, discovery, setup.exe, secrets, T-SQL, report
sql/00-server-config.sql               instance settings
sql/10-backup-jobs.sql                 backup procedures (master.dbo.DBA_*) + Agent jobs
sql/jobs/                              drop your existing Agent job scripts here (see its README)
terraform/modules/mssql-automation-shared/   S3 package, SSM document, IAM policy
terraform/modules/mssql-instance/            EBS volumes, instance config, SSM association
terraform/ssm-document/                      deploy stack: scripts -> s3://tvx-mssql-li-setup + SSM document
terraform/examples/complete/                 end-to-end example (instance + volumes + association)
tools/Start-MssqlSetup.ps1             re-run / validate from a workstation, or call from another pipeline
```

## Prerequisites

1. **Service account secret** in Secrets Manager (per environment):
   ```json
   { "username": "CORP\\svc_sqlprd", "password": "..." }
   ```
   Or use a gMSA: set `service_account_gmsa = "CORP\\gmsa_sqlprd$"` (the computer must be allowed to retrieve
   its password). An optional separate Agent account and an `sa` password secret (enables mixed mode) are supported.
2. **Instance role** with `AmazonSSMManagedInstanceCore`; the module attaches the extra policy
   (S3 package read, report write, the secrets, `kms:Decrypt` if a CMK is used, own status tag).
3. **S3 bucket** for the package/configs/reports (existing bucket, prefix `mssql-automation/`).
4. Instance reaches SSM, S3, Secrets Manager and EC2 endpoints (VPC endpoints or NAT) and a domain controller.
5. IMDSv2 enabled (the example sets `http_tokens = "required"`).

## Deploying the scripts and the SSM document

`terraform/ssm-document` is a standalone stack. It uploads the static scripts to the existing bucket
**`tvx-mssql-li-setup`** and creates the SSM Command document. The bucket is not created; the plan fails
early if it doesn't exist.

```bash
cd terraform/ssm-document
cp terraform.tfvars.example terraform.tfvars   # region + service-account secret ARNs
terraform init && terraform apply
```

What it creates:

| Resource | Details |
|---|---|
| S3 objects | `s3://tvx-mssql-li-setup/mssql-automation/package/{scripts,sql,config}/...`. Re-uploaded only when a file changes (`source_hash`). |
| SSM document | `mssql-automation-MssqlReinstall` (Command, YAML). The bucket URL is baked in as the default `PackageS3Url`. |
| IAM policy | `mssql-automation-instance` (optional, `create_instance_policy`). Attach it to the SQL Server instance role next to `AmazonSSMManagedInstanceCore`. |

Each invocation of the document runs three steps:

1. **CleanPackageFolder** empties `C:\MssqlAutomation\package` and `\instance`, so files deleted from S3 don't linger.
2. **DownloadPackage** (`aws:downloadContent`) pulls the scripts from S3 at run time. The instance holds no
   copy between runs, so a `terraform apply` with changed scripts takes effect on the next invocation.
3. **RunMssqlSetup** downloads the instance config
   `s3://tvx-mssql-li-setup/mssql-automation/instances/<instance-id>.json` (instance id from IMDSv2, or the
   optional `ConfigS3Url` parameter), then runs `scripts/Invoke-MssqlSetup.ps1`. Reboots are exit code 3010:
   the agent reboots and re-runs this step, and the script resumes from its recorded stage.

The per-instance config is written by the `mssql-instance` module (EBS volumes, edition, accounts). To run
the document by hand once that config exists:

```powershell
aws ssm send-command --region <region> --document-name mssql-automation-MssqlReinstall `
  --instance-ids <instance-id> `
  --output-s3-bucket-name tvx-mssql-li-setup --output-s3-key-prefix mssql-automation/reports/ssm-output/<instance-id>
# optional: --parameters ExtraArguments=-ValidateOnly   (or -Force)
```

`tools/Start-MssqlSetup.ps1 -Bucket tvx-mssql-li-setup ...` does the same and follows the run to the end.

## Usage (instance side)

```bash
cd terraform/examples/complete
cp terraform.tfvars.example terraform.tfvars   # fill in
terraform init && terraform apply
```

The domain join is out of scope here and stays in your existing automation. The script's first stage only
**waits** for it: `PartOfDomain`, a healthy secure channel and no pending reboot, for up to
`DomainJoinTimeoutMinutes` (default 90). Then it carries on by itself. If the join takes longer, re-run with
`tools/Start-MssqlSetup.ps1` once it's done. You can also add the join resource to the module's `depends_on`
to make the ordering explicit.

Set `wait_for_success_timeout_seconds = 7200` on the module to make `terraform apply` block until SQL Server is
installed and validated.

### Status and logs

- EC2 tag `MssqlSetupStatus` = `Success` / `Failed`
- Report: `s3://<bucket>/mssql-automation/reports/<instance-id>/report-<instance-id>.json` and
  `C:\ProgramData\MssqlAutomation\report-<instance-id>.json`
- Full log: `C:\ProgramData\MssqlAutomation\logs\mssql-setup-<date>.log`; SSM output in
  `s3://<bucket>/mssql-automation/reports/ssm-output/<instance-id>/`
- SQL setup logs: `...\Microsoft SQL Server\<nnn>\Setup Bootstrap\Log\` (summary is copied into the main log)
- Stage state: `C:\ProgramData\MssqlAutomation\state.json`

### Re-running

The run is idempotent. A second run on a finished instance does nothing. Use
`tools/Start-MssqlSetup.ps1 -Mode ValidateOnly` to re-validate. `-Mode Force` re-runs all stages. It does **not**
uninstall an instance that is already on `D:`, so it's safe for re-applying settings and jobs. If you set
`KeepSystemAsSysAdmin = false`, re-runs need the SYSTEM login re-added first.

On the box (elevated): `C:\MssqlAutomation\package\...\scripts\Invoke-MssqlSetup.ps1 -ConfigPath <json> [-Force|-ValidateOnly]`.
Outside SSM, reboots are handled by a one-shot startup scheduled task.

## Backup jobs

| Job | Default schedule | What it does |
|---|---|---|
| DBA - Backup - FULL | Sunday 00:30 (or daily) | `FULL\<db>\<db>_FULL_<ts>.bak`, all online DBs except tempdb |
| DBA - Backup - DIFF | Mon–Sat 00:30 | `DIFF\<db>\...dif`; takes a FULL instead if a DB has no base yet |
| DBA - Backup - LOG | every 15 min | `LOG\<db>\...trn` for FULL/BULK_LOGGED DBs; starts the chain with a FULL if needed |
| DBA - Backup - Cleanup | daily 05:00 | `xp_delete_file` retention (14/7/3 days) + msdb history purge (60 days) |

"Incremental" = differential **and** transaction log backups. `model` is set to FULL recovery so new databases
get log backups automatically. The LOG job skips databases in SIMPLE recovery.
Backups use `CHECKSUM` and the server's compression default. Compression is enabled on Standard (prod); Web
(nonprod) does not support it, so nonprod backups are uncompressed. Size F: accordingly. The FULL
job runs once straight after creation to seed the chain. Failures are written to the Windows event log.
To keep your current jobs, script them into `sql/jobs/` (see `sql/jobs/README.md`).

## Design notes and known caveats

- **Licensing**: the re-install uses the AMI's own `setup.exe` (auto-detected, normally `C:\SQLServerSetup`),
  so the License Included edition and product key are preserved. Validation checks the edition matches.
- **Patch level**: the AMI media is usually RTM while the pre-installed instance may be patched. Put the CU
  in a local folder (e.g. download it from S3 in a pre-step) and set `UpdateSourcePath` to slipstream it.
- **Shared features**: `INSTALLSHAREDDIR` can only move to `D:` if no shared components stay on `C:`.
  The script uninstalls the shared features it discovers. If some remain, it logs a warning and keeps the
  existing shared location (the instance itself still goes to `D:`).
- **Feature set**: `Features = "auto"` re-installs the features found on the AMI (engine, replication,
  full-text, ...). Analysis Services is not re-installed. Set an explicit list if you need a different set.
- **Disks**: volumes are matched by EBS volume id (NVMe serial), with disk size as a fallback. Keep the sizes
  distinct. If EC2Launch already brought a volume online under another letter, it gets re-lettered, and
  reformatted with 64 KB clusters only if it's empty.
- **Security**: passwords are read from Secrets Manager at run time, passed only to `setup.exe`, masked in logs
  and never written to disk. SYSTEM is made sysadmin so SSM can configure and later re-validate the instance. To harden, set
  `KeepSystemAsSysAdmin = false`: the Lockdown stage then removes it, and later `-ValidateOnly` / `-Force` runs
  need it added back. SPN registration (`RegisterSpn`) needs SPN-write rights on the account.
- The SSM step timeout is 6 h. With the default 90-minute domain wait, a full run is typically 30–60 min,
  including two reboots.

## Testing checklist (first rollout)

1. Run `terraform apply` in a non-prod account with `wait_for_success_timeout_seconds` set.
2. Check the `MssqlSetupStatus` tag and the report: every check should be `Passed`.
3. Confirm in SSMS that the service runs as the domain account and the data/log/backup default paths are E:/I:/F: and the binaries are on D:,
   then run `DBA - Backup - DIFF` and `LOG` manually and check the files on F:.
4. Run `tools/Start-MssqlSetup.ps1 -Mode ValidateOnly` to confirm a re-run is a no-op.
