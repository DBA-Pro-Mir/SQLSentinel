[CmdletBinding()]
param(
    [string]$ConfigPath = '.\Config\SQLSentinel.config.json',
    [string]$TargetInstanceName = '',
    [ValidateRange(30, 600)][int]$QueryTimeoutSeconds = 60
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$CollectorName = 'Collect-SqlErrorLog'

function Write-Info { param([string]$Message) Write-Host "[INFO] $Message" -ForegroundColor Cyan }
function Write-Warn { param([string]$Message) Write-Host "[WARN] $Message" -ForegroundColor Yellow }

function Escape-SqlText {
    param([object]$Value)
    if ($null -eq $Value -or [System.DBNull]::Value.Equals($Value)) { return '' }
    return ([string]$Value).Replace("'","''")
}

if (-not (Test-Path $ConfigPath)) { throw "Config file not found: $ConfigPath" }

Import-Module dbatools -ErrorAction Stop
Set-DbatoolsConfig -FullName 'sql.connection.trustcert' -Value $true

$config = Get-Content $ConfigPath -Raw | ConvertFrom-Json
$CentralSqlInstance = [string]$config.CentralSqlInstance
$CentralDatabase = [string]$config.CentralDatabase
$QueryTimeout = $QueryTimeoutSeconds
$LookbackDays = 30

$SqlCredential = $null
if ($config.SqlCredential.Username -and $config.SqlCredential.Password) {
    $SqlCredential = New-Object System.Management.Automation.PSCredential(
        $config.SqlCredential.Username,
        (ConvertTo-SecureString $config.SqlCredential.Password -AsPlainText -Force)
    )
}

$instances = Invoke-DbaQuery -SqlInstance $CentralSqlInstance -SqlCredential $SqlCredential -Database $CentralDatabase -Query @"
SELECT [InstanceId], [InstanceName]
FROM dbo.MonitoredInstances
WHERE [IsEnabled] = 1
ORDER BY [InstanceName];
"@ -QueryTimeout 30 -EnableException

foreach ($instance in $instances) {
    if ($TargetInstanceName -and [string]$instance.InstanceName -ine $TargetInstanceName) { continue }
    $InstanceId = [int]$instance.InstanceId
    $TargetInstance = [string]$instance.InstanceName
    $RowsCollected = 0
    $CollectionRunId = $null

    Write-Info "Collecting SQL operational summary from $TargetInstance"

    try {
        $CollectionRunId = Invoke-DbaQuery -SqlInstance $CentralSqlInstance -SqlCredential $SqlCredential -Database $CentralDatabase -As SingleValue -EnableException -Query @"
INSERT INTO dbo.CollectionRunHistory ([CollectorName],[InstanceId],[StartedAt],[Status])
OUTPUT inserted.CollectionRunId
VALUES (N'$CollectorName',$InstanceId,SYSDATETIME(),N'Running');
"@

        # Filter SQL ERRORLOG rows at source; avoid transferring entire error logs.
        # Shutdown messages are searched across archives intersecting the trailing 30-day window.
        # Today's severity/failure counts only scan archives overlapping today.
        # This intentionally keeps the original nine metric definitions intact.
        $summary = Invoke-DbaQuery -SqlInstance $TargetInstance -SqlCredential $SqlCredential -Database master -Query @"
SET NOCOUNT ON;

DECLARE @StartDate datetime = DATEADD(DAY, -$LookbackDays, GETDATE());
DECLARE @Today datetime = CONVERT(date, GETDATE());
DECLARE @LogNumber int;
DECLARE @ShutdownCount bigint = 0;
DECLARE @SystemShutdownCount bigint = 0;
DECLARE @ServiceStopCount bigint = 0;
DECLARE @SeverityCount bigint = 0;
DECLARE @FailureCount bigint = 0;

CREATE TABLE #Logs
(
    [ArchiveNo] int NOT NULL,
    [LogDate] datetime NOT NULL,
    [LogSize] bigint NULL
);

INSERT INTO #Logs
EXEC [master].[dbo].[sp_enumerrorlogs];

CREATE TABLE #Matches
(
    [LogDate] datetime,
    [ProcessInfo] nvarchar(50),
    [Text] nvarchar(max)
);

-- Include the log already active when the 30-day window began.
DECLARE [ShutdownCursor] CURSOR LOCAL FAST_FORWARD FOR
SELECT [ArchiveNo]
FROM #Logs
WHERE [LogDate] >= @StartDate
   OR [ArchiveNo] = (
        SELECT TOP (1) [ArchiveNo]
        FROM #Logs
        WHERE [LogDate] < @StartDate
        ORDER BY [ArchiveNo] ASC
   )
ORDER BY [ArchiveNo];

OPEN [ShutdownCursor];
FETCH NEXT FROM [ShutdownCursor] INTO @LogNumber;

WHILE @@FETCH_STATUS = 0
BEGIN
    TRUNCATE TABLE #Matches;

    -- Both historical shutdown phrases contain 'terminating'.
    INSERT INTO #Matches
    EXEC [master].[dbo].[xp_readerrorlog]
        @LogNumber, 1, N'terminating', NULL, @StartDate, NULL, N'asc';

    SELECT
        @SystemShutdownCount = @SystemShutdownCount
            + COUNT_BIG(CASE WHEN [Text] LIKE N'%terminating because of a system shutdown%' THEN 1 END),
        @ServiceStopCount = @ServiceStopCount
            + COUNT_BIG(CASE WHEN [Text] LIKE N'%terminating in response to a ''stop'' request%' THEN 1 END),
        @ShutdownCount = @ShutdownCount
            + COUNT_BIG(CASE
                WHEN [Text] LIKE N'%terminating because of a system shutdown%'
                  OR [Text] LIKE N'%terminating in response to a ''stop'' request%'
                THEN 1 END)
    FROM #Matches
    WHERE [LogDate] >= @StartDate;

    FETCH NEXT FROM [ShutdownCursor] INTO @LogNumber;
END;

CLOSE [ShutdownCursor];
DEALLOCATE [ShutdownCursor];

-- The previous archive may contain part of today if the log cycled today.
DECLARE [TodayCursor] CURSOR LOCAL FAST_FORWARD FOR
SELECT [ArchiveNo]
FROM #Logs
WHERE [LogDate] >= @Today
   OR [ArchiveNo] = (
        SELECT TOP (1) [ArchiveNo]
        FROM #Logs
        WHERE [LogDate] < @Today
        ORDER BY [ArchiveNo] ASC
   )
ORDER BY [ArchiveNo];

OPEN [TodayCursor];
FETCH NEXT FROM [TodayCursor] INTO @LogNumber;

WHILE @@FETCH_STATUS = 0
BEGIN
    TRUNCATE TABLE #Matches;
    INSERT INTO #Matches
    EXEC [master].[dbo].[xp_readerrorlog]
        @LogNumber, 1, N'Severity', NULL, @Today, NULL, N'asc';

    SELECT @SeverityCount = @SeverityCount + COUNT_BIG(*)
    FROM #Matches
    WHERE [LogDate] >= @Today AND [Text] LIKE N'%Severity%';

    TRUNCATE TABLE #Matches;
    INSERT INTO #Matches
    EXEC [master].[dbo].[xp_readerrorlog]
        @LogNumber, 1, N'fail', NULL, @Today, NULL, N'asc';

    SELECT @FailureCount = @FailureCount + COUNT_BIG(*)
    FROM #Matches
    WHERE [LogDate] >= @Today AND [Text] LIKE N'%fail%';

    FETCH NEXT FROM [TodayCursor] INTO @LogNumber;
END;

CLOSE [TodayCursor];
DEALLOCATE [TodayCursor];

SELECT
    SYSDATETIME() AS [CaptureTime],
    @SeverityCount AS [SeverityEventsToday],
    @FailureCount AS [FailureEventsToday],
    DATEDIFF_BIG(SECOND, CONVERT(datetime2(0), '19700101'),
        (SELECT [sqlserver_start_time] FROM [sys].[dm_os_sys_info])) AS [SqlServerStartEpochSeconds],
    @ShutdownCount AS [ShutdownCount30Days],
    @SystemShutdownCount AS [SystemShutdownCount30Days],
    @ServiceStopCount AS [ServiceStopCount30Days],
    CONVERT(decimal(19,2),
        DATEDIFF(MINUTE, (SELECT [sqlserver_start_time] FROM [sys].[dm_os_sys_info]),
            SYSDATETIME()) / 60.0) AS [SqlUptimeHours],
    CONVERT(decimal(19,2),
        DATEDIFF(MINUTE, (SELECT [sqlserver_start_time] FROM [sys].[dm_os_sys_info]),
            SYSDATETIME()) / 1440.0) AS [DaysSinceLastRestart];

DROP TABLE #Matches;
DROP TABLE #Logs;
"@ -QueryTimeout $QueryTimeout -EnableException | Select-Object -First 1

        if ($null -eq $summary) {
            throw "SQL operational summary returned no rows."
        }

        $captureTime = ([datetime]$summary.CaptureTime).ToString('yyyy-MM-dd HH:mm:ss')
        $currentStartEpoch = [decimal]$summary.SqlServerStartEpochSeconds

        $previousStartEpoch = Invoke-DbaQuery `
            -SqlInstance $CentralSqlInstance `
            -SqlCredential $SqlCredential `
            -Database $CentralDatabase `
            -As SingleValue `
            -EnableException `
            -Query @"
SELECT TOP (1)
    [MetricValue]
FROM dbo.MetricSnapshot
WHERE [InstanceId] = $InstanceId
  AND [SourceCollector] = N'$CollectorName'
  AND [MetricCategory] = N'SqlOperational'
  AND [ObjectName] = N'SqlOperationalSummary'
  AND [CounterName] = N'SqlServerStartEpochSeconds'
ORDER BY [CaptureTime] DESC, [MetricSnapshotId] DESC;
"@

        $restartDetected = 0
        if ($null -ne $previousStartEpoch -and
            -not [System.DBNull]::Value.Equals($previousStartEpoch) -and
            [decimal]$previousStartEpoch -ne $currentStartEpoch) {
            $restartDetected = 1
        }

        $metrics = @(
            @{ Name='SeverityEventsToday'; Value=[decimal]$summary.SeverityEventsToday; Unit='count' },
            @{ Name='FailureEventsToday'; Value=[decimal]$summary.FailureEventsToday; Unit='count' },
            @{ Name='SqlServerStartEpochSeconds'; Value=$currentStartEpoch; Unit='epoch_sec' },
            @{ Name='RestartDetected'; Value=[decimal]$restartDetected; Unit='count' },
            @{ Name='ShutdownCount30Days'; Value=[decimal]$summary.ShutdownCount30Days; Unit='count' },
            @{ Name='SystemShutdownCount30Days'; Value=[decimal]$summary.SystemShutdownCount30Days; Unit='count' },
            @{ Name='ServiceStopCount30Days'; Value=[decimal]$summary.ServiceStopCount30Days; Unit='count' },
            @{ Name='SqlUptimeHours'; Value=[decimal]$summary.SqlUptimeHours; Unit='hours' },
            @{ Name='DaysSinceLastRestart'; Value=[decimal]$summary.DaysSinceLastRestart; Unit='days' }
        )

        foreach ($metric in $metrics) {
            Invoke-DbaQuery -SqlInstance $CentralSqlInstance -SqlCredential $SqlCredential -Database $CentralDatabase -EnableException -Query @"
INSERT INTO dbo.MetricSnapshot
(
    [InstanceId],
    [CaptureTime],
    [DatabaseName],
    [ObjectName],
    [CounterName],
    [InstanceName],
    [MetricCategory],
    [MetricValue],
    [MetricType],
    [Unit],
    [SourceCollector]
)
VALUES
(
    $InstanceId,
    '$captureTime',
    NULL,
    N'SqlOperationalSummary',
    N'$($metric.Name)',
    NULL,
    N'SqlOperational',
    $($metric.Value),
    N'Gauge',
    N'$($metric.Unit)',
    N'$CollectorName'
);
"@ | Out-Null

            $RowsCollected++
        }

        Invoke-DbaQuery -SqlInstance $CentralSqlInstance -SqlCredential $SqlCredential -Database $CentralDatabase -EnableException -Query @"
UPDATE dbo.CollectionRunHistory
SET [FinishedAt]=SYSDATETIME(),
    [Status]=N'Success',
    [RowsCollected]=$RowsCollected,
    [DurationMs]=DATEDIFF(MILLISECOND,[StartedAt],SYSDATETIME()),
    [ErrorMessage]=NULL
WHERE [CollectionRunId]=$CollectionRunId;
"@ | Out-Null

        Write-Info "Completed $TargetInstance. Rows collected: $RowsCollected"
    }
    catch {
        $err = $_.Exception.Message
        Write-Warn ("Failed collecting SQL operational summary from {0}: {1}" -f $TargetInstance,$err)

        if ($null -ne $CollectionRunId) {
            $safeError = Escape-SqlText $err
            Invoke-DbaQuery -SqlInstance $CentralSqlInstance -SqlCredential $SqlCredential -Database $CentralDatabase -Query @"
UPDATE dbo.CollectionRunHistory
SET [FinishedAt]=SYSDATETIME(),
    [Status]=N'Failed',
    [RowsCollected]=$RowsCollected,
    [DurationMs]=DATEDIFF(MILLISECOND,[StartedAt],SYSDATETIME()),
    [ErrorMessage]=N'$safeError'
WHERE [CollectionRunId]=$CollectionRunId;
"@ | Out-Null
        }
    }
}

Write-Info "$CollectorName completed"
