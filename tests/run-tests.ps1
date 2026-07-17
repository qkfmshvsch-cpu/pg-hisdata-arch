param()

$ErrorActionPreference = 'Stop'

function Get-PostgresConnectionIdentity {
    param(
        [Parameter(Mandatory = $true)]
        [string] $ConnectionUrl
    )

    $uri = $null
    if (-not [System.Uri]::TryCreate($ConnectionUrl, [System.UriKind]::Absolute, [ref]$uri)) {
        throw "Connection URL '$ConnectionUrl' must be an absolute postgres:// or postgresql:// URL."
    }

    if ($uri.Scheme -notin @('postgres', 'postgresql')) {
        throw "Connection URL '$ConnectionUrl' must use the postgres:// or postgresql:// scheme."
    }

    if ([string]::IsNullOrWhiteSpace($uri.Host)) {
        throw "Connection URL '$ConnectionUrl' must include a host name."
    }

    $uri = [System.Uri] $ConnectionUrl
    $dbPath = $uri.AbsolutePath.TrimStart('/')
    if ([string]::IsNullOrWhiteSpace($dbPath)) {
        throw "Connection URL '$ConnectionUrl' must include a database name."
    }

    [pscustomobject]@{
        HostName     = $uri.Host.ToLowerInvariant()
        PortNumber   = if ($uri.IsDefaultPort) { 5432 } else { $uri.Port }
        DatabaseName = [System.Uri]::UnescapeDataString($dbPath)
    }
}

function Test-SamePostgresDatabaseTarget {
    param(
        [Parameter(Mandatory = $true)]
        [psobject] $SourceIdentity,

        [Parameter(Mandatory = $true)]
        [psobject] $DestIdentity
    )

    return $SourceIdentity.HostName -eq $DestIdentity.HostName `
        -and $SourceIdentity.PortNumber -eq $DestIdentity.PortNumber `
        -and $SourceIdentity.DatabaseName -eq $DestIdentity.DatabaseName
}

function Assert-DisposableArchiveTestTargets {
    param(
        [Parameter(Mandatory = $true)]
        [psobject] $SourceIdentity,

        [Parameter(Mandatory = $true)]
        [psobject] $DestIdentity,

        [AllowEmptyString()]
        [string] $Confirmation,

        [AllowEmptyString()]
        [string] $AllowNonTestDatabaseNames
    )

    if ($Confirmation -cne 'YES_I_KNOW_THIS_IS_DESTRUCTIVE') {
        throw 'PG_ARCHIVE_TEST_CONFIRM must equal YES_I_KNOW_THIS_IS_DESTRUCTIVE because the test suite drops schemas and test objects.'
    }

    $namesLookDisposable = $SourceIdentity.DatabaseName -match '(?i)test' `
        -and $DestIdentity.DatabaseName -match '(?i)test'

    if (-not $namesLookDisposable -and $AllowNonTestDatabaseNames -cne 'YES_I_ACCEPT_NON_TEST_DATABASE_NAMES') {
        throw 'Both database names must contain "test". For controlled CI only, set PG_ARCHIVE_TEST_ALLOW_NON_TEST_DATABASES=YES_I_ACCEPT_NON_TEST_DATABASE_NAMES as a second explicit override.'
    }
}

function Invoke-ArchiveTestHarness {
    $scriptRoot = $PSScriptRoot
    $sourceTestFile = Join-Path $scriptRoot '01_schema_test.sql'
    $archiveFlowTestFile = Join-Path $scriptRoot '02_archive_flow_test.sql'

    $sourceUrl = $env:PG_ARCHIVE_TEST_SOURCE_URL
    $destUrl = $env:PG_ARCHIVE_TEST_DEST_URL

    if ([string]::IsNullOrWhiteSpace($sourceUrl)) {
        throw 'PG_ARCHIVE_TEST_SOURCE_URL must be set to a non-empty PostgreSQL connection URL.'
    }

    if ([string]::IsNullOrWhiteSpace($destUrl)) {
        throw 'PG_ARCHIVE_TEST_DEST_URL must be set to a non-empty PostgreSQL connection URL.'
    }

    $sourceIdentity = Get-PostgresConnectionIdentity -ConnectionUrl $sourceUrl
    $destIdentity = Get-PostgresConnectionIdentity -ConnectionUrl $destUrl

    if (Test-SamePostgresDatabaseTarget -SourceIdentity $sourceIdentity -DestIdentity $destIdentity) {
        throw 'PG_ARCHIVE_TEST_SOURCE_URL and PG_ARCHIVE_TEST_DEST_URL must not identify the same PostgreSQL database (same host, effective port, and database name).'
    }

    Assert-DisposableArchiveTestTargets `
        -SourceIdentity $sourceIdentity `
        -DestIdentity $destIdentity `
        -Confirmation $env:PG_ARCHIVE_TEST_CONFIRM `
        -AllowNonTestDatabaseNames $env:PG_ARCHIVE_TEST_ALLOW_NON_TEST_DATABASES

    $psql = Get-Command psql -ErrorAction SilentlyContinue
    if ($null -eq $psql) {
        throw 'psql must be available on PATH before running the test harness.'
    }

    $sourceDbName = $sourceIdentity.DatabaseName
    $runSuffix = '{0:x}-{1}' -f $PID, [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()

    & $psql.Source `
        -v ON_ERROR_STOP=1 `
        -v "archive_source_url=$sourceUrl" `
        -v "archive_dest_url=$destUrl" `
        -v "archive_source_dbname=$sourceDbName" `
        -v "archive_source_proof=runner-source-url" `
        -v "archive_test_run_suffix=$runSuffix" `
        -f $sourceTestFile `
        $sourceUrl

    & $psql.Source `
        -v ON_ERROR_STOP=1 `
        -v "archive_source_url=$sourceUrl" `
        -v "archive_dest_url=$destUrl" `
        -v "archive_source_dbname=$sourceDbName" `
        -v "archive_source_proof=runner-source-url" `
        -v "archive_test_run_suffix=$runSuffix" `
        -f $archiveFlowTestFile `
        $sourceUrl
}

if ($MyInvocation.InvocationName -ne '.') {
    Invoke-ArchiveTestHarness
}
