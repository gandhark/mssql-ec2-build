/* ------------------------------------------------------------------------------------------
   10-backup-jobs.sql  -  backup procedures and SQL Server Agent jobs (idempotent: re-runnable).

   Layout on the backup drive ({{BackupDir}}):
       FULL\<database>\<database>_FULL_yyyymmdd_hhmmss.bak
       DIFF\<database>\<database>_DIFF_yyyymmdd_hhmmss.dif    ("incremental" = SQL Server differential)
       LOG \<database>\<database>_LOG_yyyymmdd_hhmmss.trn

   Jobs:
       DBA - Backup - FULL     full backup of all online databases        (weekly or daily)
       DBA - Backup - DIFF     differential backup on the remaining days   (disabled when FULL is daily)
       DBA - Backup - LOG      log backup of FULL / BULK_LOGGED databases  every {{LogIntervalMinutes}} min
       DBA - Backup - Cleanup  delete old backup files + trim msdb history
------------------------------------------------------------------------------------------ */
USE [master];
GO

IF OBJECT_ID(N'dbo.DBA_BackupDatabases', N'P') IS NOT NULL DROP PROCEDURE dbo.DBA_BackupDatabases;
GO
CREATE PROCEDURE dbo.DBA_BackupDatabases
    @Type  nvarchar(4),                              -- FULL | DIFF | LOG
    @Root  nvarchar(400) = N'{{BackupDir}}'
AS
BEGIN
    SET NOCOUNT ON;
    IF @Type NOT IN (N'FULL', N'DIFF', N'LOG')
    BEGIN
        RAISERROR(N'@Type must be FULL, DIFF or LOG', 16, 1);
        RETURN;
    END;

    DECLARE @db sysname, @kind nvarchar(4), @dir nvarchar(4000), @file nvarchar(4000),
            @ts nvarchar(20), @errors int = 0, @msg nvarchar(4000);

    SET @ts = REPLACE(REPLACE(REPLACE(CONVERT(nvarchar(19), SYSDATETIME(), 120), N'-', N''), N':', N''), N' ', N'_');

    DECLARE dbs CURSOR LOCAL FAST_FORWARD FOR
        SELECT d.name,
               CASE
                   WHEN @Type = N'FULL' THEN N'FULL'
                   -- no differential base yet (new / restored db) -> take a FULL instead
                   WHEN @Type = N'DIFF' AND mf.differential_base_lsn IS NULL THEN N'FULL'
                   WHEN @Type = N'DIFF' THEN N'DIFF'
                   -- log chain not started yet -> take a FULL first
                   WHEN @Type = N'LOG'  AND rs.last_log_backup_lsn IS NULL THEN N'FULL'
                   ELSE N'LOG'
               END
        FROM sys.databases d
        JOIN sys.database_recovery_status rs ON rs.database_id = d.database_id
        LEFT JOIN sys.master_files mf ON mf.database_id = d.database_id AND mf.file_id = 1
        WHERE d.name <> N'tempdb'
          AND d.state = 0                      -- ONLINE
          AND d.is_in_standby = 0
          AND d.source_database_id IS NULL     -- not a snapshot
          AND sys.fn_hadr_backup_is_preferred_replica(d.name) = 1
          AND NOT (@Type = N'DIFF' AND d.name = N'master')
          AND NOT (@Type = N'LOG'  AND (d.recovery_model_desc = N'SIMPLE' OR d.name IN (N'master', N'model') OR d.is_read_only = 1))
        ORDER BY d.name;

    OPEN dbs;
    FETCH NEXT FROM dbs INTO @db, @kind;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        BEGIN TRY
            SET @dir  = @Root + N'\' + @kind + N'\' + @db;
            EXEC master.sys.xp_create_subdir @dir;
            SET @file = @dir + N'\' + @db + N'_' + @kind + N'_' + @ts +
                        CASE @kind WHEN N'FULL' THEN N'.bak' WHEN N'DIFF' THEN N'.dif' ELSE N'.trn' END;

            IF @kind = N'FULL'
                BACKUP DATABASE @db TO DISK = @file WITH CHECKSUM, INIT, STATS = 25;
            ELSE IF @kind = N'DIFF'
                BACKUP DATABASE @db TO DISK = @file WITH DIFFERENTIAL, CHECKSUM, INIT, STATS = 25;
            ELSE
                BACKUP LOG @db TO DISK = @file WITH CHECKSUM, INIT;

            PRINT N'OK   ' + @kind + N'  ' + @db + N'  -> ' + @file;
        END TRY
        BEGIN CATCH
            SET @errors += 1;
            SET @msg = N'FAIL ' + @kind + N'  ' + @db + N': ' + ERROR_MESSAGE();
            PRINT @msg;
        END CATCH;
        FETCH NEXT FROM dbs INTO @db, @kind;
    END;
    CLOSE dbs; DEALLOCATE dbs;

    IF @errors > 0 RAISERROR(N'%d database backup(s) failed - see job step output.', 16, 1, @errors);
END;
GO

IF OBJECT_ID(N'dbo.DBA_CleanupBackups', N'P') IS NOT NULL DROP PROCEDURE dbo.DBA_CleanupBackups;
GO
CREATE PROCEDURE dbo.DBA_CleanupBackups
    @Root          nvarchar(400) = N'{{BackupDir}}',
    @DaysFull      int = {{RetentionDaysFull}},
    @DaysDiff      int = {{RetentionDaysDiff}},
    @DaysLog       int = {{RetentionDaysLog}},
    @DaysHistory   int = 60
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @p nvarchar(4000), @d datetime;

    -- xp_delete_file only removes genuine SQL Server backup files; last arg 1 = include first-level subfolders.
    SET @p = @Root + N'\FULL\'; SET @d = DATEADD(DAY, -@DaysFull, GETDATE());
    EXEC master.sys.xp_delete_file 0, @p, N'bak', @d, 1;

    SET @p = @Root + N'\DIFF\'; SET @d = DATEADD(DAY, -@DaysDiff, GETDATE());
    EXEC master.sys.xp_delete_file 0, @p, N'dif', @d, 1;

    SET @p = @Root + N'\LOG\';  SET @d = DATEADD(DAY, -@DaysLog, GETDATE());
    EXEC master.sys.xp_delete_file 0, @p, N'trn', @d, 1;

    SET @d = DATEADD(DAY, -@DaysHistory, GETDATE());
    EXEC msdb.dbo.sp_delete_backuphistory @oldest_date = @d;
    EXEC msdb.dbo.sp_purge_jobhistory @oldest_date = @d;
END;
GO

/* ------------------------------------------------------------------------------------------ */
USE [msdb];
GO
IF NOT EXISTS (SELECT 1 FROM msdb.dbo.syscategories WHERE name = N'Database Maintenance' AND category_class = 1)
    EXEC msdb.dbo.sp_add_category @class = N'JOB', @type = N'LOCAL', @name = N'Database Maintenance';
GO

IF OBJECT_ID(N'tempdb..#CreateJob') IS NOT NULL DROP PROCEDURE #CreateJob;
GO
-- Temporary helper: (re)creates a single-step T-SQL job with one schedule.
CREATE PROCEDURE #CreateJob
    @Name          sysname,
    @Description   nvarchar(512),
    @Command       nvarchar(max),
    @Enabled       tinyint,
    @FreqType      int,
    @FreqInterval  int,
    @SubdayType    int = 0,
    @SubdayInt     int = 0,
    @Recurrence    int = 0,
    @StartTime     int = 0
AS
BEGIN
    SET NOCOUNT ON;
    IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @Name)
        EXEC msdb.dbo.sp_delete_job @job_name = @Name, @delete_unused_schedule = 1;

    EXEC msdb.dbo.sp_add_job
         @job_name = @Name, @enabled = @Enabled, @description = @Description,
         @category_name = N'Database Maintenance', @owner_login_name = N'{{JobOwner}}',
         @notify_level_eventlog = 2;          -- write to the Windows event log on failure

    EXEC msdb.dbo.sp_add_jobstep
         @job_name = @Name, @step_name = N'Run', @subsystem = N'TSQL', @database_name = N'master',
         @command = @Command, @retry_attempts = 1, @retry_interval = 5,
         @on_success_action = 1, @on_fail_action = 2, @flags = 4;   -- 4 = write step output to job history

    DECLARE @sched sysname = @Name + N' - schedule';
    EXEC msdb.dbo.sp_add_jobschedule
         @job_name = @Name, @name = @sched, @enabled = 1,
         @freq_type = @FreqType, @freq_interval = @FreqInterval,
         @freq_subday_type = @SubdayType, @freq_subday_interval = @SubdayInt,
         @freq_recurrence_factor = @Recurrence, @active_start_time = @StartTime;

    EXEC msdb.dbo.sp_add_jobserver @job_name = @Name, @server_name = N'(local)';
END;
GO

-- freq_type: 4 = daily, 8 = weekly.  Weekly freq_interval is a day bitmask (Sun=1, Mon=2 ... Sat=64).
EXEC #CreateJob
     @Name = N'DBA - Backup - FULL',
     @Description = N'Full backup of all online user and system databases to {{BackupDir}}\FULL. Managed by MssqlAutomation.',
     @Command = N'EXEC master.dbo.DBA_BackupDatabases @Type = N''FULL'';',
     @Enabled = 1, @FreqType = {{FullFreqType}}, @FreqInterval = {{FullFreqInterval}},
     @Recurrence = 1, @StartTime = {{FullStartTime}};

EXEC #CreateJob
     @Name = N'DBA - Backup - DIFF',
     @Description = N'Differential (incremental) backup to {{BackupDir}}\DIFF on days without a full backup. Managed by MssqlAutomation.',
     @Command = N'EXEC master.dbo.DBA_BackupDatabases @Type = N''DIFF'';',
     @Enabled = {{DiffEnabled}}, @FreqType = 8, @FreqInterval = {{DiffFreqInterval}},
     @Recurrence = 1, @StartTime = {{DiffStartTime}};

EXEC #CreateJob
     @Name = N'DBA - Backup - LOG',
     @Description = N'Transaction log backup of FULL / BULK_LOGGED databases to {{BackupDir}}\LOG. Managed by MssqlAutomation.',
     @Command = N'EXEC master.dbo.DBA_BackupDatabases @Type = N''LOG'';',
     @Enabled = 1, @FreqType = 4, @FreqInterval = 1,
     @SubdayType = 4, @SubdayInt = {{LogIntervalMinutes}}, @Recurrence = 0, @StartTime = 0;

EXEC #CreateJob
     @Name = N'DBA - Backup - Cleanup',
     @Description = N'Deletes backups older than the retention (FULL {{RetentionDaysFull}}d / DIFF {{RetentionDaysDiff}}d / LOG {{RetentionDaysLog}}d) and trims msdb history. Managed by MssqlAutomation.',
     @Command = N'EXEC master.dbo.DBA_CleanupBackups;',
     @Enabled = 1, @FreqType = 4, @FreqInterval = 1,
     @Recurrence = 0, @StartTime = {{CleanupStartTime}};
GO

DROP PROCEDURE #CreateJob;
GO

-- Seed the backup chain straight away so DIFF / LOG jobs have a base.
EXEC msdb.dbo.sp_start_job @job_name = N'DBA - Backup - FULL';
GO
