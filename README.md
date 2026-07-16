# aks-start-stop-automation (Bicep)

A self-contained Bicep template that schedules an **Azure Automation** runbook to **start** and **stop** every AKS cluster in a resource group on a recurring weekly schedule. Single-tenant, agentless (managed identity), **no Logic App and no API connectors**.

This is the **policy-friendly sibling** of [**omarmciver/aks-start-stop-logic-app**](https://github.com/omarmciver/aks-start-stop-logic-app). Same job, same ARM-direct approach, different host — for environments where the Logic Apps **Consumption** tier (`Microsoft.Logic/workflows`) or its managed connectors are blocked by Azure Policy.

Deploys at **resource-group scope**.

## Which one should I use?

| | [Logic App (Consumption)](https://github.com/omarmciver/aks-start-stop-logic-app) | Automation runbook (this repo) |
|---|---|---|
| Core resource | `Microsoft.Logic/workflows` + `Microsoft.Web/connections` | `Microsoft.Automation/automationAccounts` |
| Cost | Pay-per-execution (effectively $0 at 2 runs/day) | **Free tier**: 500 job-minutes/month (a start+stop uses a few) |
| Blocked by "no Consumption Logic Apps" / "no connectors" policy | ✅ Yes | ❌ No — this is the workaround |
| Logic | List RG → filter `managedClusters` → POST `start`/`stop` per cluster | **Identical** (same ARM control-plane calls) |
| Identity | One managed identity per workflow | One managed identity on the Automation Account |

> Prefer the Logic App where you can — it's less to manage. Use this when Consumption / connectors are unavailable.

**Two more siblings** for tighter policy constraints:
- [**aks-start-stop-functions**](https://github.com/omarmciver/aks-start-stop-functions) — timer Function App on a **Basic B1** plan (~$13/mo). For when Consumption *and* Automation are blocked and B1 is your lowest allowed plan.
- [**aks-start-stop-logic-app → `standard/`**](https://github.com/omarmciver/aks-start-stop-logic-app/tree/main/standard) — Logic Apps **Standard** on a WS1 plan (~$175/mo). For when you already run a WS1 plan.

## What it creates

| Resource | Count | Purpose |
|---|---|---|
| `Microsoft.Automation/automationAccounts` | 1 | Free-tier account with a system-assigned managed identity |
| `.../powerShell72Modules` (`Az.Accounts`) | 1 | Imported explicitly — not guaranteed pre-installed in the PS 7.2 runtime |
| `.../runbooks` | 2 | Start/stop runbook + node-pool scaling runbook (only one is scheduled, per `schedulerMode`) |
| `.../schedules` | up to 2 | Weekly `aks-start` and `aks-stop` schedules |
| `.../jobSchedules` | up to 2 | Bind each schedule to the runbook with the right `Action` |
| `Microsoft.Authorization/roleAssignments` | optional | Lets the identity list + start/stop the clusters |

The runbook runs as the Automation Account's managed identity and calls the ARM control plane directly — no `Az.Aks` module required:

```
GET  /subscriptions/{sub}/resourceGroups/{rg}/resources?api-version=...   # list
     where type == 'Microsoft.ContainerService/managedClusters'           # filter (client-side)
POST {clusterId}/start|stop?api-version=...                               # act, per cluster
```

## Scheduler modes

Two mutually-exclusive behaviors, chosen with `schedulerMode`:

| Mode | Off-hours action | Cost | API-server Private Endpoint |
|---|---|---|---|
| **`StopStart`** (default) | `az aks stop` (control plane deallocated) | lowest | ❌ **breaks** — stop/start recreates the Private Link Service, leaving a dangling PE |
| **`ScaleNodePools`** | user pools → 0, system pool → `systemPoolMinCount` | 1 system node + control plane | ✅ **survives** — control plane + PLS stay up |

Use **`ScaleNodePools`** when the cluster's API server is fronted by a Private Endpoint you can't easily recreate (e.g. a cross-tenant Bastion PE): `az aks stop` tears down and recreates the Private Link Service, leaving the PE dangling (Disconnected). Scaling keeps the control plane alive so the PE never disconnects — trading a small always-on system-node cost for eliminating the breakage.

**How scale state is preserved:** the runbook is stateless, so on scale-down it stashes each pool's prior size in the **cluster's tags** (`aksched-restore-<pool>`, plus an `aksched-state=scaled-down` guard) and reads them back on scale-up. Autoscaling pools have their `min`/`max` stashed, the autoscaler disabled for the off-hours count, and re-enabled on restore. Pools are scaled **one at a time** (AKS rejects concurrent operations, returning 409), so a run takes a few minutes per pool — factor that into the Free tier's 500 job-min/month if you have many clusters/pools.

> **RBAC:** the **Azure Kubernetes Service Contributor Role** (already granted) covers `agentPools/write` and the cluster tag write. If you hit 403s, ensure the identity has `Microsoft.ContainerService/managedClusters/write` + `.../agentPools/write`.

## Prerequisite: the runbook script must be reachable

Automation publishes runbook content from a **URI** (Bicep can't inline it). The `runbookContentUri` parameter defaults to this repo's raw GitHub URL:

```
https://raw.githubusercontent.com/omarmciver/aks-start-stop-automation/main/runbooks/Set-AksClusterState.ps1
```

So for the default to work, **push this repo (public) before you deploy**. If your fork is private or you're air-gapped, upload `runbooks/Set-AksClusterState.ps1` to a storage blob and override:

```bash
-p runbookContentUri='https://<account>.blob.core.windows.net/<container>/Set-AksClusterState.ps1?<SAS>'
```

## Deploy

```bash
# Using the example parameter file
az deployment group create \
  --resource-group rg-my-aks \
  --template-file main.bicep \
  --parameters main.bicepparam

# Or inline
az deployment group create -g rg-my-aks -f main.bicep \
  -p timeZone='Eastern Standard Time' startHour=8 stopHour=18
```

> The deploying principal needs rights to create role assignments (Owner or User Access Administrator on the RG). If it doesn't, deploy with `createRoleAssignment=false` and grant the two roles to the identity yourself (see the `managedIdentityPrincipalId` output).

## Parameters

| Name | Type | Default | Description |
|---|---|---|---|
| `location` | string | `resourceGroup().location` | Region for the Automation Account. |
| `namePrefix` | string | `aks-scheduler` | Prefix for names (`<prefix>-automation`). |
| `timeZone` | string | `UTC` | **Windows** tz ID (e.g. `GMT Standard Time`, `Central Standard Time`). Schedule clock times are interpreted here. |
| `startHour` | int (0–23) | `8` | Hour to start. |
| `stopHour` | int (0–23) | `18` | Hour to stop. |
| `onTheseDays` | array | Mon–Fri | Days the schedule runs (full weekday names). |
| `enableStart` / `enableStop` | bool | `true` | Toggle each schedule + job schedule. |
| `aksApiVersion` | string | `2023-01-01` | API version for the start/stop action. |
| `resourcesApiVersion` | string | `2021-04-01` | API version for the RG resource list. |
| `runbookContentUri` | string | this repo's raw URL | Where to fetch the runbook script (see prerequisite above). |
| `azAccountsModuleVersion` | string | `2.19.0` | Az.Accounts version imported into the PS 7.2 runtime (7.2-stable 2.x pin). |
| `schedulerMode` | string | `StopStart` | `StopStart` (az aks stop/start) or `ScaleNodePools` (scale pools, keeps the PE alive). |
| `nodePoolRunbookContentUri` | string | this repo's raw URL | Source of the scaling runbook (`ScaleNodePools` mode). |
| `systemPoolMinCount` | int | `1` | System pool off-hours node count (`ScaleNodePools` mode; AKS min 1). |
| `createRoleAssignment` | bool | `true` | Auto-assign RBAC to the identity. |
| `roleDefinitionIds` | array | `[Reader, AKS Contributor]` | Built-in role **GUIDs** granted to the identity. |
| `tags` | object | `{}` | Tags on the Automation Account. |

## Outputs

| Name | Description |
|---|---|
| `automationAccountName` | Name of the created Automation Account. |
| `managedIdentityPrincipalId` | Principal ID of the managed identity (grant RBAC to this if `createRoleAssignment=false`). |
| `runbookName` | Name of the runbook. |
| `scheduleNames` | Names of the created schedules. |

## Notes & gotchas

- **Time zone / first run.** Schedule times are naive local times interpreted in `timeZone` (DST-aware). No `Z`/offset is emitted on purpose — a `Z` would force the run to UTC. The schedules anchor to *tomorrow* (Automation requires `startTime` ≥ 5 min in the future); the `weekDays` filter, not the anchor date, governs which days actually run. Verify the next-run time in the portal after the first deploy.
- **Changing a schedule's parameters on redeploy.** `jobSchedules` use deterministic GUID names so redeploys are idempotent — **but** the resource provider rejects a parameter change on an existing job schedule. If you change `startHour`/`stopHour`/`timeZone`/API versions, delete the affected job schedule first (or the whole Automation Account) and redeploy.
- **Free tier.** 500 job-minutes/month, no SLA. A start+stop pair costs a few minutes/day — comfortably free. Bump `sku.name` to `Basic` in `main.bicep` if you outgrow it.
- **Least privilege.** The identity gets **Reader** (to list) + **Azure Kubernetes Service Contributor** (to start/stop) on the resource group only.
- **Runtime lifecycle (PowerShell 7.2).** This template uses the self-contained "classic" runbook experience (`runbookType: PowerShell72` + a typed `powerShell72Modules` import) because it deploys in one Bicep pass with no extra resources. PS 7.2 is *retired* (still creatable and running, but Microsoft recommends 7.4). Az.Accounts is pinned to `2.19.0`, a 2.x release that is stable on the 7.2 sandbox (newer 4.x can hit assembly-load conflicts there). **To migrate to 7.4**, switch to the *Runtime Environments* model: add a `Microsoft.Automation/automationAccounts/runtimeEnvironments` resource (language `PowerShell`, version `7.4`, with Az packages defined inline), then set the runbook to `runbookType: 'PowerShell'` + `runtimeEnvironment: '<env-name>'` and drop the `powerShell72Modules` import. There is no typed `powerShell74Modules` resource — 7.4 module management is only via Runtime Environments.
