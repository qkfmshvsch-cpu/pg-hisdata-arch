param()

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'run-tests.ps1')

$source = Get-PostgresConnectionIdentity -ConnectionUrl 'postgresql://source_user@LOCALHOST/source_db'
if ($source.HostName -ne 'localhost' -or $source.PortNumber -ne 5432 -or $source.DatabaseName -ne 'source_db') {
    throw "Unexpected normalized source identity: $($source | ConvertTo-Json -Compress)"
}

$sameDbDest = Get-PostgresConnectionIdentity -ConnectionUrl 'postgres://dest_user@localhost:5432/source_db?sslmode=disable'
if (-not (Test-SamePostgresDatabaseTarget -SourceIdentity $source -DestIdentity $sameDbDest)) {
    throw 'Expected same host + effective port + database name to be rejected as the same PostgreSQL database.'
}

$differentHostDest = Get-PostgresConnectionIdentity -ConnectionUrl 'postgresql://dest_user@archive-host:5432/source_db'
if (Test-SamePostgresDatabaseTarget -SourceIdentity $source -DestIdentity $differentHostDest) {
    throw 'Expected different hosts with the same database name to be allowed.'
}

$differentPortDest = Get-PostgresConnectionIdentity -ConnectionUrl 'postgresql://dest_user@localhost:5433/source_db'
if (Test-SamePostgresDatabaseTarget -SourceIdentity $source -DestIdentity $differentPortDest) {
    throw 'Expected a different effective port to identify a different PostgreSQL database.'
}

$guardRejectedMissingConfirmation = $false
try {
    Assert-DisposableArchiveTestTargets -SourceIdentity $source -DestIdentity $differentHostDest -Confirmation '' -AllowNonTestDatabaseNames ''
}
catch {
    $guardRejectedMissingConfirmation = $_.Exception.Message -like '*PG_ARCHIVE_TEST_CONFIRM*'
}
if (-not $guardRejectedMissingConfirmation) {
    throw 'Expected the destructive-test guard to reject a missing confirmation.'
}

$guardRejectedUnsafeNames = $false
try {
    Assert-DisposableArchiveTestTargets -SourceIdentity $source -DestIdentity $differentHostDest -Confirmation 'YES_I_KNOW_THIS_IS_DESTRUCTIVE' -AllowNonTestDatabaseNames ''
}
catch {
    $guardRejectedUnsafeNames = $_.Exception.Message -like '*Both database names must contain*test*'
}
if (-not $guardRejectedUnsafeNames) {
    throw 'Expected the destructive-test guard to reject database names that do not contain test.'
}

$safeSource = Get-PostgresConnectionIdentity -ConnectionUrl 'postgresql://u@localhost/pg_archive_source_test'
$safeDest = Get-PostgresConnectionIdentity -ConnectionUrl 'postgresql://u@archive-host/pg_archive_dest_test'
Assert-DisposableArchiveTestTargets -SourceIdentity $safeSource -DestIdentity $safeDest -Confirmation 'YES_I_KNOW_THIS_IS_DESTRUCTIVE' -AllowNonTestDatabaseNames ''
Assert-DisposableArchiveTestTargets -SourceIdentity $source -DestIdentity $differentHostDest -Confirmation 'YES_I_KNOW_THIS_IS_DESTRUCTIVE' -AllowNonTestDatabaseNames 'YES_I_ACCEPT_NON_TEST_DATABASE_NAMES'

'SELF-CHECK OK: URL parsing, target separation, and destructive-test guards behave as expected.'
