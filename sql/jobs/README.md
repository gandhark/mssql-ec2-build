# Custom / existing Agent jobs

Every `*.sql` file in this folder is executed (in name order) after the standard backup jobs
from `10-backup-jobs.sql` are created. Use it to keep your team's existing SQL Server Agent jobs
as part of the standard build:

1. In SSMS on an existing server: right-click the job > Script Job as > CREATE To > File.
2. Save it here, e.g. `20-index-maintenance.sql`, `30-integrity-check.sql`.
3. Make the script re-runnable - add at the top:
   ```sql
   IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = N'My Job')
       EXEC msdb.dbo.sp_delete_job @job_name = N'My Job';
   GO
   ```
4. Hard-coded paths can use the same tokens as the built-in scripts, e.g. `{{BackupDir}}`,
   `{{InstanceName}}`, `{{JobOwner}}`. Unknown `{{...}}` tokens make the run fail on purpose.

Batches are split on `GO` lines; one connection is used per file.
