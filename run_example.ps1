# =============================================================================
# Astra Luxury Travel - Agent Ranking Example Runner
#
# Usage:
#   .\run_example.ps1
#   .\run_example.ps1 -Server ".\SQLEXPRESS05" -Database "AmeriSaveAssessment"
#
# This script:
#   1. Deploys the ranking objects from BUILD_DEV.sql
#   2. Calls dbo.spGet_TravelAgentRanking with a realistic example
#   3. Displays the stack-ranked result in the console
# =============================================================================

param(
    [string]$Server = ".\SQLEXPRESS05",
    [string]$Database = "AmeriSaveAssessment"
)

$ErrorActionPreference = "Stop"

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Definition
$BuildScript = Join-Path $ScriptDir "BUILD_DEV.sql"

if (-not (Test-Path $BuildScript)) {
    Write-Error "BUILD_DEV.sql not found at: $BuildScript"
}

Write-Host "Deploying ranking objects to $Server / $Database ..." -ForegroundColor Cyan
sqlcmd -S $Server -d $Database -E -i $BuildScript -b

if ($LASTEXITCODE -ne 0) {
    Write-Error "BUILD_DEV.sql failed. Check SQL Server connection and instance name."
}

Write-Host "`nExecuting agent ranking example ...`n" -ForegroundColor Cyan
$ExampleQuery = @"
SET NOCOUNT ON;
EXEC dbo.spGet_TravelAgentRanking
    @CustomerName        = 'Rowan Scott',
    @CommunicationMethod = 'Phone Call',
    @LeadSource          = 'Organic',
    @Destination         = 'Mars',
    @LaunchLocation      = 'Dallas-Fort Worth Launch Complex';
"@

sqlcmd -S $Server -d $Database -E -Q $ExampleQuery -y 30 -Y 30

if ($LASTEXITCODE -ne 0) {
    Write-Error "spGet_TravelAgentRanking execution failed."
}

Write-Host "`nDone." -ForegroundColor Green
