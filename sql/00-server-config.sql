/* ------------------------------------------------------------------------------------------
   00-server-config.sql  -  instance-level settings applied after the re-install.
   {{Token}} values are filled in by Invoke-MssqlSetup.ps1 from the config file.
   Batches are separated by GO (handled by the PowerShell runner, not sqlcmd).
------------------------------------------------------------------------------------------ */
SET NOCOUNT ON;
EXEC sys.sp_configure N'show advanced options', 1;
RECONFIGURE WITH OVERRIDE;
GO

EXEC sys.sp_configure N'max server memory (MB)',          {{MaxServerMemoryMB}};
EXEC sys.sp_configure N'max degree of parallelism',       {{MaxDop}};
EXEC sys.sp_configure N'cost threshold for parallelism',  {{CostThreshold}};
EXEC sys.sp_configure N'optimize for ad hoc workloads',   1;
EXEC sys.sp_configure N'remote admin connections',        1;   -- DAC over TCP for emergencies
EXEC sys.sp_configure N'backup checksum default',         1;
RECONFIGURE WITH OVERRIDE;
GO

-- Backup compression is not available in every edition (e.g. Web/Express) - ignore if refused.
BEGIN TRY
    EXEC sys.sp_configure N'backup compression default', 1;
    RECONFIGURE WITH OVERRIDE;
END TRY
BEGIN CATCH
    PRINT N'backup compression default not supported on this edition: ' + ERROR_MESSAGE();
END CATCH;
GO

-- Keep more error logs.
EXEC master.dbo.xp_instance_regwrite
     N'HKEY_LOCAL_MACHINE', N'Software\Microsoft\MSSQLServer\MSSQLServer', N'NumErrorLogs', REG_DWORD, {{ErrorLogCount}};
GO

-- SQL Agent job history retention.
EXEC msdb.dbo.sp_set_sqlagent_properties @jobhistory_max_rows = 10000, @jobhistory_max_rows_per_job = 500;
GO

-- Sensible autogrowth for databases created from model (avoid 1 MB / 10% growth).
ALTER DATABASE [model] MODIFY FILE (NAME = N'modeldev', FILEGROWTH = 256MB);
ALTER DATABASE [model] MODIFY FILE (NAME = N'modellog', FILEGROWTH = 256MB);
GO

-- New databases inherit FULL recovery from model, so the LOG job (and point-in-time restore) covers them.
IF (SELECT recovery_model_desc FROM sys.databases WHERE name = N'model') <> N'FULL'
    ALTER DATABASE [model] SET RECOVERY FULL;
GO
