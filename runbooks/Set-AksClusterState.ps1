<#
.SYNOPSIS
    Starts or stops every AKS cluster in a resource group.

.DESCRIPTION
    Runs inside an Azure Automation Account as its SYSTEM-ASSIGNED managed identity.
    Mirrors the ARM-direct approach of the sibling Logic App template
    (omarmciver/aks-start-stop-logic-app): it lists the managed clusters in the target
    resource group and POSTs the start/stop action to the ARM control plane, per cluster.

    Deliberately uses Invoke-AzRestMethod (part of Az.Accounts, pre-installed in every
    Automation Account) instead of Start-AzAksCluster / Stop-AzAksCluster. That avoids
    importing the Az.Aks module into the account entirely.

.PARAMETER Action
    'start' or 'stop'. Passed by the linked job schedule.

.PARAMETER SubscriptionId
    Subscription containing the resource group. Injected from Bicep (subscription().subscriptionId).

.PARAMETER ResourceGroupName
    Resource group whose AKS clusters are acted on. Injected from Bicep (resourceGroup().name).

.PARAMETER AksApiVersion
    ARM API version for the per-cluster start/stop action.

.PARAMETER ResourcesApiVersion
    ARM API version for the resource-group resource list call.

.NOTES
    Least-privilege identity: Reader (list) + Azure Kubernetes Service Contributor (start/stop).
#>
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('start', 'stop')]
    [string] $Action,

    [Parameter(Mandatory = $true)]
    [string] $SubscriptionId,

    [Parameter(Mandatory = $true)]
    [string] $ResourceGroupName,

    [string] $AksApiVersion = '2023-01-01',

    [string] $ResourcesApiVersion = '2021-04-01'
)

$ErrorActionPreference = 'Stop'
$verb = $Action.ToLowerInvariant()

Write-Output "[$(Get-Date -Format o)] AKS '$verb' requested for RG '$ResourceGroupName' (sub $SubscriptionId)."

# 1. Authenticate as the Automation account's system-assigned managed identity.
Write-Output 'Connecting with system-assigned managed identity...'
$null = Disable-AzContextAutosave -Scope Process
$null = Connect-AzAccount -Identity -SubscriptionId $SubscriptionId

# 2. List AKS clusters in the resource group (list-all, then filter client-side —
#    identical semantics to the Logic App's "where type == managedClusters").
$listPath = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/resources?api-version=$ResourcesApiVersion"
$listResp = Invoke-AzRestMethod -Method GET -Path $listPath
if ([int]$listResp.StatusCode -ge 400) {
    throw "Failed to list resources in '$ResourceGroupName' (HTTP $($listResp.StatusCode)): $($listResp.Content)"
}

$clusters = @(
    ($listResp.Content | ConvertFrom-Json).value |
        Where-Object { $_.type -eq 'Microsoft.ContainerService/managedClusters' }
)

if ($clusters.Count -eq 0) {
    Write-Output "No AKS clusters found in '$ResourceGroupName'. Nothing to $verb."
    return
}

Write-Output "Found $($clusters.Count) AKS cluster(s): $($clusters.name -join ', ')"

# 3. Fire the start/stop action per cluster. AKS start/stop is a long-running op that
#    returns 202 Accepted; fire-and-forget is intended for a scheduler.
$failures = [System.Collections.Generic.List[string]]::new()
foreach ($cluster in $clusters) {
    $actionPath = "$($cluster.id)/${verb}?api-version=$AksApiVersion"
    Write-Output "-> $verb '$($cluster.name)'..."
    try {
        $resp = Invoke-AzRestMethod -Method POST -Path $actionPath
        if ([int]$resp.StatusCode -ge 400) {
            throw "HTTP $($resp.StatusCode): $($resp.Content)"
        }
        Write-Output "   accepted (HTTP $($resp.StatusCode))."
    }
    catch {
        Write-Warning "   FAILED to $verb '$($cluster.name)': $($_.Exception.Message)"
        $failures.Add($cluster.name)
    }
}

if ($failures.Count -gt 0) {
    throw "Failed to $verb $($failures.Count) of $($clusters.Count) cluster(s): $($failures -join ', ')"
}

Write-Output "[$(Get-Date -Format o)] AKS '$verb' dispatched for all $($clusters.Count) cluster(s)."
