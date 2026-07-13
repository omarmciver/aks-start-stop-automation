using 'main.bicep'

// Windows time-zone ID (not IANA). Schedule clock times are interpreted in this zone.
param timeZone = 'Central Standard Time'

// Start 08:00, stop 18:00, Monday–Friday (onTheseDays defaults to Mon–Fri).
param startHour = 8
param stopHour = 18

// If you fork this repo or host the script elsewhere, override the runbook source:
// param runbookContentUri = 'https://raw.githubusercontent.com/<you>/aks-start-stop-automation/main/runbooks/Set-AksClusterState.ps1'
