<#
.SYNOPSIS
    Scales AKS node pools instead of stopping the cluster, so the control plane and
    its API-server Private Link Service stay alive (avoids breaking a cross-tenant
    Private Endpoint that `az aks stop` would tear down).

.DESCRIPTION
    Runs in Azure Automation as the account's system-assigned managed identity and
    calls ARM directly (Invoke-AzRestMethod).

    scale-down: every USER pool -> 0, the SYSTEM pool -> SystemPoolMinCount (default 1).
    scale-up:   restore each pool to the size stashed on scale-down.

    State is dynamically stashed in the CLUSTER's tags (the runbook is stateless):
      aksched-restore-<pool> = 'manual:<count>'  |  'auto:<min>:<max>'
      aksched-state          = 'scaled-down'     (guard against double scale-down)

    Autoscaler-aware: an autoscaling pool has its enable/min/max stashed, the
    autoscaler is disabled for the off-hours count, and re-enabled on restore.

.NOTES
    AKS serializes cluster operations, so pools are scaled one at a time, waiting for
    each to reach 'Succeeded' before the next (concurrent PUTs return 409).
#>
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('scale-down', 'scale-up')]
    [string] $Action,

    [Parameter(Mandatory = $true)]
    [string] $SubscriptionId,

    [Parameter(Mandatory = $true)]
    [string] $ResourceGroupName,

    [int] $SystemPoolMinCount = 1,

    [string] $AgentPoolApiVersion = '2025-02-01',
    [string] $ClusterApiVersion = '2025-02-01',
    [string] $ResourcesApiVersion = '2021-04-01',

    [int] $OperationTimeoutSeconds = 900
)

$ErrorActionPreference = 'Stop'

$restorePrefix = 'aksched-restore-'
$stateTag = 'aksched-state'
$stateScaledDown = 'scaled-down'
$readOnlyProps = @('provisioningState', 'currentOrchestratorVersion', 'nodeImageVersion')

# --- helpers ---------------------------------------------------------------

function Invoke-Arm {
    param([string] $Method, [string] $Path, $Body)
    $args = @{ Method = $Method; Path = $Path }
    if ($null -ne $Body) { $args.Payload = ($Body | ConvertTo-Json -Depth 25) }
    $resp = Invoke-AzRestMethod @args
    if ([int]$resp.StatusCode -ge 400) {
        throw "ARM $Method $Path -> HTTP $($resp.StatusCode): $($resp.Content)"
    }
    return $resp.Content | ConvertFrom-Json
}

function Set-Prop { param($Obj, $Name, $Value) $Obj | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force }
function Remove-Prop { param($Obj, $Name) if ($Obj.PSObject.Properties.Name -contains $Name) { $Obj.PSObject.Properties.Remove($Name) } }

function Wait-PoolReady {
    param([string] $PoolPath)
    $deadline = (Get-Date).AddSeconds($OperationTimeoutSeconds)
    do {
        Start-Sleep -Seconds 15
        $state = (Invoke-Arm GET "${PoolPath}?api-version=$AgentPoolApiVersion").properties.provisioningState
        if ($state -eq 'Succeeded') { return }
        if ($state -eq 'Failed' -or $state -eq 'Canceled') { throw "Pool '$PoolPath' provisioning $state." }
    } while ((Get-Date) -lt $deadline)
    throw "Timed out after ${OperationTimeoutSeconds}s waiting for pool '$PoolPath' (last state: $state)."
}

# GET the pool, strip read-only fields, apply the mutation scriptblock, PUT it back.
# GET-modify-PUT preserves every other pool property (vmSize, taints, zones, ...).
function Update-Pool {
    param([string] $PoolPath, [scriptblock] $Mutate)
    $pool = Invoke-Arm GET "${PoolPath}?api-version=$AgentPoolApiVersion"
    $props = $pool.properties
    foreach ($ro in $readOnlyProps) { Remove-Prop $props $ro }
    & $Mutate $props
    Invoke-Arm PUT "${PoolPath}?api-version=$AgentPoolApiVersion" @{ properties = $props } | Out-Null
    Wait-PoolReady $PoolPath
}

function Get-ClusterTags {
    param($Cluster)
    $tags = @{}
    if ($Cluster.tags) { $Cluster.tags.PSObject.Properties | ForEach-Object { $tags[$_.Name] = "$($_.Value)" } }
    return $tags
}

function Set-ClusterTags {
    param([string] $ClusterId, [hashtable] $Tags)
    Invoke-Arm PATCH "${ClusterId}?api-version=$ClusterApiVersion" @{ tags = $Tags } | Out-Null
}

# --- main ------------------------------------------------------------------

$null = Disable-AzContextAutosave -Scope Process
$null = Connect-AzAccount -Identity -SubscriptionId $SubscriptionId

Write-Output "[$([DateTimeOffset]::UtcNow.ToString('o'))] AKS node-pool '$Action' for RG '$ResourceGroupName' (sub $SubscriptionId)."

$listResp = Invoke-Arm GET "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/resources?api-version=$ResourcesApiVersion"
$clusters = @($listResp.value | Where-Object { $_.type -eq 'Microsoft.ContainerService/managedClusters' })
if ($clusters.Count -eq 0) {
    Write-Output "No AKS clusters in '$ResourceGroupName'. Nothing to do."
    return
}

$failures = [System.Collections.Generic.List[string]]::new()

foreach ($clusterRef in $clusters) {
    $clusterId = $clusterRef.id
    $clusterName = $clusterRef.name
    try {
        $cluster = Invoke-Arm GET "${clusterId}?api-version=$ClusterApiVersion"
        $tags = Get-ClusterTags $cluster
        $pools = @((Invoke-Arm GET "${clusterId}/agentPools?api-version=$AgentPoolApiVersion").value)

        if ($Action -eq 'scale-down') {
            if ($tags[$stateTag] -eq $stateScaledDown) {
                Write-Output "  '$clusterName' already $stateScaledDown - skipping."
                continue
            }
            # User pools first (drain workloads), system pool last (keeps DNS up longest).
            $ordered = @($pools | Where-Object { $_.properties.mode -ne 'System' }) + @($pools | Where-Object { $_.properties.mode -eq 'System' })
            foreach ($pool in $ordered) {
                $name = $pool.name
                $p = $pool.properties
                $isSystem = $p.mode -eq 'System'
                $target = if ($isSystem) { $SystemPoolMinCount } else { 0 }

                if ($p.enableAutoScaling) {
                    $tags["$restorePrefix$name"] = "auto:$($p.minCount):$($p.maxCount)"
                }
                else {
                    $tags["$restorePrefix$name"] = "manual:$($p.count)"
                }

                Write-Output "  '$clusterName/$name' ($($p.mode)) -> $target"
                Update-Pool "${clusterId}/agentPools/$name" {
                    param($props)
                    Set-Prop $props 'enableAutoScaling' $false
                    Remove-Prop $props 'minCount'
                    Remove-Prop $props 'maxCount'
                    Set-Prop $props 'count' $target
                }
            }
            $tags[$stateTag] = $stateScaledDown
            Set-ClusterTags $clusterId $tags
            Write-Output "  '$clusterName' scaled down; state stashed in tags."
        }
        else {
            if ($tags[$stateTag] -ne $stateScaledDown) {
                Write-Output "  '$clusterName' not in '$stateScaledDown' state - nothing to restore."
                continue
            }
            # System pool first (capacity for system services), then user pools.
            $ordered = @($pools | Where-Object { $_.properties.mode -eq 'System' }) + @($pools | Where-Object { $_.properties.mode -ne 'System' })
            foreach ($pool in $ordered) {
                $name = $pool.name
                $stash = $tags["$restorePrefix$name"]
                if ([string]::IsNullOrEmpty($stash)) {
                    Write-Output "  '$clusterName/$name' - no stashed state, leaving as-is."
                    continue
                }
                $parts = $stash.Split(':')
                Write-Output "  '$clusterName/$name' restore <- $stash"
                Update-Pool "${clusterId}/agentPools/$name" {
                    param($props)
                    if ($parts[0] -eq 'auto') {
                        Set-Prop $props 'enableAutoScaling' $true
                        Set-Prop $props 'minCount' ([int]$parts[1])
                        Set-Prop $props 'maxCount' ([int]$parts[2])
                        Set-Prop $props 'count' ([int]$parts[1])
                    }
                    else {
                        Set-Prop $props 'enableAutoScaling' $false
                        Remove-Prop $props 'minCount'
                        Remove-Prop $props 'maxCount'
                        Set-Prop $props 'count' ([int]$parts[1])
                    }
                }
                $tags.Remove("$restorePrefix$name")
            }
            $tags.Remove($stateTag)
            Set-ClusterTags $clusterId $tags
            Write-Output "  '$clusterName' restored; stash tags cleared."
        }
    }
    catch {
        Write-Warning "  FAILED on '$clusterName': $($_.Exception.Message)"
        $failures.Add($clusterName)
    }
}

if ($failures.Count -gt 0) {
    throw "Node-pool '$Action' failed for $($failures.Count) cluster(s): $($failures -join ', ')"
}
Write-Output "[$([DateTimeOffset]::UtcNow.ToString('o'))] AKS node-pool '$Action' complete."
