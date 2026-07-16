metadata description = 'Schedules an Azure Automation runbook to start/stop (or, in ScaleNodePools mode, scale the node pools of) every AKS cluster in this resource group on a weekly recurrence. Agentless (managed identity), no Logic App / connector. Policy-friendly alternative to omarmciver/aks-start-stop-logic-app. Deploy at resource-group scope.'

targetScope = 'resourceGroup'

// ---------------------------------------------------------------------------
// Parameters
// ---------------------------------------------------------------------------

@description('Region for the Automation Account.')
param location string = resourceGroup().location

@description('Prefix for created resource names. The Automation Account becomes <prefix>-automation.')
param namePrefix string = 'aks-scheduler'

@description('Windows time-zone ID (NOT IANA), e.g. UTC, GMT Standard Time, Central Standard Time, Pacific Standard Time. The schedule clock times below are interpreted in this zone.')
param timeZone string = 'UTC'

@description('Hour of day (0-23) to start the clusters.')
@minValue(0)
@maxValue(23)
param startHour int = 8

@description('Hour of day (0-23) to stop the clusters.')
@minValue(0)
@maxValue(23)
param stopHour int = 18

@description('Days the schedule runs (full weekday names).')
param onTheseDays array = [
  'Monday'
  'Tuesday'
  'Wednesday'
  'Thursday'
  'Friday'
]

@description('Create the start schedule + job schedule.')
param enableStart bool = true

@description('Create the stop schedule + job schedule.')
param enableStop bool = true

@description('ARM API version for the AKS start/stop action.')
param aksApiVersion string = '2023-01-01'

@description('ARM API version for the resource-group resource list call.')
param resourcesApiVersion string = '2021-04-01'

@description('Publicly reachable URI of the runbook PowerShell script. Default targets this repo on GitHub (repo must be public + pushed before first deploy). For private repos, point this at a storage blob SAS URL instead.')
param runbookContentUri string = 'https://raw.githubusercontent.com/omarmciver/aks-start-stop-automation/main/runbooks/Set-AksClusterState.ps1'

@description('Az.Accounts version imported into the PowerShell 7.2 runtime (provides Connect-AzAccount + Invoke-AzRestMethod). Pinned to a 7.2-stable 2.x release to avoid assembly-load conflicts on the 7.2 sandbox; the runtime does not guarantee it pre-installed, so it is imported explicitly.')
param azAccountsModuleVersion string = '2.19.0'

@description('Scheduler behavior. StopStart = az aks stop/start (lowest cost, but tears down the API-server PLS and breaks a cross-tenant Private Endpoint). ScaleNodePools = scale user pools to 0 and the system pool to systemPoolMinCount, keeping the control plane + PLS alive so the PE survives. The two modes are mutually exclusive.')
@allowed([
  'StopStart'
  'ScaleNodePools'
])
param schedulerMode string = 'StopStart'

@description('Publicly reachable URI of the node-pool scaling runbook (used when schedulerMode = ScaleNodePools).')
param nodePoolRunbookContentUri string = 'https://raw.githubusercontent.com/omarmciver/aks-start-stop-automation/main/runbooks/Set-AksNodePoolState.ps1'

@description('Node count the SYSTEM pool is scaled to off-hours in ScaleNodePools mode (AKS requires >= 1).')
@minValue(1)
param systemPoolMinCount int = 1

@description('Assign roles to the Automation Account managed identity so it can list and start/stop the clusters. Set false to manage RBAC yourself.')
param createRoleAssignment bool = true

@description('Built-in role definition GUIDs granted to the managed identity (default: least privilege for this task).')
param roleDefinitionIds array = [
  'acdd72a7-3385-48ef-bd42-f606fba81ae7' // Reader - list resources in the RG
  'ed7f3fbd-7b88-4dd4-9017-9adb7ce333f8' // Azure Kubernetes Service Contributor Role - start/stop
]

@description('Tags applied to the Automation Account.')
param tags object = {}

@description('Do not set. Used to compute a safe future schedule start time (Automation requires startTime >= 5 min in the future).')
param baseTime string = utcNow()

// ---------------------------------------------------------------------------
// Variables
// ---------------------------------------------------------------------------

var automationAccountName = '${namePrefix}-automation'
var runbookName = 'Set-AksClusterState'

// Schedule startTime must be at least 5 minutes in the future at deploy time and
// is not idempotent on redeploy. Anchor both schedules to tomorrow's date so the
// value is always safely in the future regardless of the hour or deploy time.
// The weekDays filter (not the anchor date) governs which days actually run.
//
// IMPORTANT: no 'Z'/offset suffix. A trailing 'Z' would force UTC and the job
// would fire at <hour> UTC regardless of `timeZone`. Emitting a naive local time
// lets Azure Automation interpret the clock time in `timeZone` (DST-aware).
var scheduleDate = substring(dateTimeAdd(baseTime, 'P1D'), 0, 10)
var startTimeValue = '${scheduleDate}T${padLeft(string(startHour), 2, '0')}:00:00'
var stopTimeValue = '${scheduleDate}T${padLeft(string(stopHour), 2, '0')}:00:00'

// Parameters passed to the runbook by each job schedule. Keys are case-sensitive
// and must match the param() block in Set-AksClusterState.ps1.
var commonRunbookParams = {
  SubscriptionId: subscription().subscriptionId
  ResourceGroupName: resourceGroup().name
  AksApiVersion: aksApiVersion
  ResourcesApiVersion: resourcesApiVersion
}

var isStopStart = schedulerMode == 'StopStart'
var isScale = schedulerMode == 'ScaleNodePools'
var nodePoolRunbookName = 'Set-AksNodePoolState'
var nodePoolCommonParams = {
  SubscriptionId: subscription().subscriptionId
  ResourceGroupName: resourceGroup().name
  SystemPoolMinCount: string(systemPoolMinCount)
}

// ---------------------------------------------------------------------------
// Automation Account (system-assigned managed identity, Free tier)
// ---------------------------------------------------------------------------

resource automationAccount 'Microsoft.Automation/automationAccounts@2024-10-23' = {
  name: automationAccountName
  location: location
  tags: tags
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    sku: {
      name: 'Free' // 500 job-minutes/month free; a start+stop pair uses only a few
    }
  }
}

// Az.Accounts is NOT guaranteed pre-installed for the PowerShell 7.2 runtime, so
// import it explicitly. It provides Connect-AzAccount and Invoke-AzRestMethod.
resource azAccountsModule 'Microsoft.Automation/automationAccounts/powerShell72Modules@2023-11-01' = {
  parent: automationAccount
  name: 'Az.Accounts'
  properties: {
    contentLink: {
      uri: 'https://www.powershellgallery.com/api/v2/package/Az.Accounts/${azAccountsModuleVersion}'
    }
  }
}

// One runbook, parameterised by Action=start|stop (mirrors the two Start/Stop
// workflows of the Logic App variant, but single-tenant and connector-free).
resource runbook 'Microsoft.Automation/automationAccounts/runbooks@2024-10-23' = {
  parent: automationAccount
  name: runbookName
  location: location
  tags: tags
  properties: {
    runbookType: 'PowerShell72'
    logProgress: false
    logVerbose: false
    description: 'Start/stop every AKS cluster in this resource group. Runs as the account managed identity; calls ARM directly.'
    publishContentLink: {
      // Setting publishContentLink auto-publishes the runbook (no separate publish step).
      uri: runbookContentUri
    }
  }
  dependsOn: [
    azAccountsModule
  ]
}

// Second runbook: scales node pools (user->0, system->min) instead of stopping the
// cluster, keeping the API-server PLS alive so a cross-tenant PE never disconnects.
// Always deployed; only scheduled when schedulerMode = ScaleNodePools.
resource nodePoolRunbook 'Microsoft.Automation/automationAccounts/runbooks@2024-10-23' = {
  parent: automationAccount
  name: nodePoolRunbookName
  location: location
  tags: tags
  properties: {
    runbookType: 'PowerShell72'
    logProgress: false
    logVerbose: false
    description: 'Scale AKS node pools off-hours and restore on-hours (dynamic tag-stash, autoscaler-aware). Avoids the PE-breaking stop/start.'
    publishContentLink: {
      uri: nodePoolRunbookContentUri
    }
  }
  dependsOn: [
    azAccountsModule
  ]
}

// ---------------------------------------------------------------------------
// Schedules + job schedules (on-hours / off-hours)
// ---------------------------------------------------------------------------

resource startSchedule 'Microsoft.Automation/automationAccounts/schedules@2024-10-23' = if (enableStart) {
  parent: automationAccount
  name: 'aks-start'
  properties: {
    description: 'Start AKS clusters'
    frequency: 'Week'
    interval: 1
    startTime: startTimeValue
    timeZone: timeZone
    advancedSchedule: {
      weekDays: onTheseDays
    }
  }
}

resource startJobSchedule 'Microsoft.Automation/automationAccounts/jobSchedules@2024-10-23' = if (enableStart && isStopStart) {
  parent: automationAccount
  // Deterministic GUID => idempotent redeploys. NOTE: changing the parameters below
  // on an existing deployment requires deleting this job schedule first (the RP
  // treats a PUT to an existing GUID as a conflict).
  name: guid(automationAccount.id, runbookName, 'start')
  properties: {
    schedule: {
      name: startSchedule.name
    }
    runbook: {
      name: runbook.name
    }
    parameters: union(commonRunbookParams, {
      Action: 'start'
    })
  }
}

// ScaleNodePools mode: on-hours schedule restores the pools.
resource scaleUpJobSchedule 'Microsoft.Automation/automationAccounts/jobSchedules@2024-10-23' = if (enableStart && isScale) {
  parent: automationAccount
  name: guid(automationAccount.id, nodePoolRunbookName, 'scale-up')
  properties: {
    schedule: {
      name: startSchedule.name
    }
    runbook: {
      name: nodePoolRunbook.name
    }
    parameters: union(nodePoolCommonParams, {
      Action: 'scale-up'
    })
  }
}

// ---------------------------------------------------------------------------
// Schedules + job schedules (stop)
// ---------------------------------------------------------------------------

resource stopSchedule 'Microsoft.Automation/automationAccounts/schedules@2024-10-23' = if (enableStop) {
  parent: automationAccount
  name: 'aks-stop'
  properties: {
    description: 'Stop AKS clusters'
    frequency: 'Week'
    interval: 1
    startTime: stopTimeValue
    timeZone: timeZone
    advancedSchedule: {
      weekDays: onTheseDays
    }
  }
}

resource stopJobSchedule 'Microsoft.Automation/automationAccounts/jobSchedules@2024-10-23' = if (enableStop && isStopStart) {
  parent: automationAccount
  name: guid(automationAccount.id, runbookName, 'stop')
  properties: {
    schedule: {
      name: stopSchedule.name
    }
    runbook: {
      name: runbook.name
    }
    parameters: union(commonRunbookParams, {
      Action: 'stop'
    })
  }
}

// ScaleNodePools mode: off-hours schedule scales the pools down.
resource scaleDownJobSchedule 'Microsoft.Automation/automationAccounts/jobSchedules@2024-10-23' = if (enableStop && isScale) {
  parent: automationAccount
  name: guid(automationAccount.id, nodePoolRunbookName, 'scale-down')
  properties: {
    schedule: {
      name: stopSchedule.name
    }
    runbook: {
      name: nodePoolRunbook.name
    }
    parameters: union(nodePoolCommonParams, {
      Action: 'scale-down'
    })
  }
}

// ---------------------------------------------------------------------------
// RBAC: let the managed identity list + start/stop the clusters in this RG
// ---------------------------------------------------------------------------

resource roleAssignments 'Microsoft.Authorization/roleAssignments@2022-04-01' = [
  for roleId in (createRoleAssignment ? roleDefinitionIds : []): {
    name: guid(resourceGroup().id, automationAccount.id, roleId)
    scope: resourceGroup()
    properties: {
      principalId: automationAccount.identity.principalId
      roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleId)
      principalType: 'ServicePrincipal'
    }
  }
]

// ---------------------------------------------------------------------------
// Outputs
// ---------------------------------------------------------------------------

@description('Name of the created Automation Account.')
output automationAccountName string = automationAccount.name

@description('Principal ID of the Automation Account managed identity (grant RBAC to this if createRoleAssignment=false).')
output managedIdentityPrincipalId string = automationAccount.identity.principalId

@description('Name of the start/stop runbook.')
output runbookName string = runbook.name

@description('Name of the node-pool scaling runbook.')
output nodePoolRunbookName string = nodePoolRunbook.name

@description('Active scheduler mode.')
output activeSchedulerMode string = schedulerMode

@description('Names of the created schedules.')
output scheduleNames array = union(enableStart ? ['aks-start'] : [], enableStop ? ['aks-stop'] : [])
