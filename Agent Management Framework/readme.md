# Agent Management Framework

A consistent set of techniques, scripts, and monitors for managing MSP-sold agents in NinjaOne (e.g. SentinelOne, DNSFilter, Arctic Wolf, ConnectSecure, Huntress). It is not intended for client-specific applications.

- **Custom fields** set the desired behavior of each agent and hold the data needed to install it, such as install tokens.
- **Dynamic Policies** apply compound conditions that check the desired behavior, start installation/uninstallation, and monitor agent service status.
- **One script per agent** handles Install, Uninstall, Reinstall (when broken), and Uninstall and Prevent Reinstallation (sets a custom field override).

Compared to older custom-field-driven deployment models (e.g. separate enable/disable/mode fields per agent), this approach needs fewer custom fields, simpler scripts, and keeps behavior in policies and dropdown-driven configuration.

## How It Fits Together

```text
Deployment Behavior field        Install / Uninstall / No Action, set at Org, Location, or Device
        │
        ▼
Target Rule                      matches devices where the field is Install or Uninstall
        │
        ▼
Agent policy                     one per agent and device role (Workstations / Servers)
        │
        ▼
Compound condition               e.g. "field = Install AND service doesn't exist"
        │
        ▼
Agent Management script          runs with no variables set and follows the field
```

## Setup Checklist

1. [Create the custom fields](#custom-fields)
2. [Create the Agent Management script](#agent-management-script)
3. [Create the Toolkit script](#toolkit-script-optional) (optional)
4. [Create the Target Rule and policies](#dynamic-policies)
5. [Create device groups](#groups-optional) (optional)

Names used throughout this guide (scripts, fields, policies, conditions, groups) are examples - follow `<your standards and guidelines>`. The exceptions are the script variables `Manual Override` and `Action`, which the templates read as `$env:manualOverride` and `$env:action`.

Templates in this directory:

| File | Purpose |
| --- | --- |
| `agent-management-framework-template.ps1` | Install / uninstall / reinstall lifecycle script |
| `agent-toolkit-template.ps1` | Ancillary actions on an installed agent |
| [Azure Blob Hosting/](Azure%20Blob%20Hosting/readme.md) | Optional helpers for private file downloads and log uploads |

## Custom Fields

### Deployment Behavior

One dropdown field per agent drives everything else.

| Setting | Value |
| --- | --- |
| Name/Label | `<App Name> Deployment Behavior` |
| Type | Dropdown |
| Options | `Install`, `No Action`, `Uninstall`. Do **not** mark `No Action` as Default - it immediately fills values on lower-level fields when editing custom fields on the same page. |
| Required | No - allow it to be unset |
| Inheritance | Org, Location, and Device in most cases. Don't scope it to System only - it is meant to be overridden. |
| Automations | Read/Write - scripts read it to decide what to do, and write it for Uninstall and Prevent Reinstallation |
| API | Read (Read/Write in some cases) |
| Technician access | Editable by all, or Editable only by the relevant role levels |
| Description | List any scripts/APIs that use this field, per `<your standards and guidelines>` |
| Tooltip | Explain that this field changes application deployment behavior |

### Installation Tokens and Keys

- Use a **Secure** field for sensitive/privileged or very long tokens. Secure fields mask the value, log access, and reduce clutter on custom field screens. Use **Text** for simple, non-sensitive strings.
- Name them consistently, e.g. `<App Name> Token`, `<App Name> Key`.
- Scope inheritance to where overrides are actually needed - see [System-Level Fields](#system-level-fields).

### Other Fields as Needed

- Name them consistently, e.g. `<App Name> Install Type`, `<App Name> Org ID`, `<App Name> Region`.
- Scope inheritance as for tokens - see [System-Level Fields](#system-level-fields).

### System-Level Fields

For values that are truly global - such as one deployment token or account ID shared by every client - use a **System** level field. System sits above Org, so the value is set once and applies everywhere.

- Only enable Org/Location/Device inheritance if you expect to override the value somewhere. Otherwise leave it at System to reduce clutter and prevent accidental per-org changes.
- Because the value affects your whole fleet, restrict Technician access so co-managed client roles and Tier 1 helpdesk get **Read** or **No Access** (never Editable). Reserve Edit access for the roles that manage the framework.
- The Deployment Behavior field is the exception - it is meant to be overridden per Org/Location/Device.

### Organizing the Fields

Consider grouping every agent's Deployment Behavior field, plus related Org-level fields (tokens, install modes, multi-select device-type options), onto one Organization custom field tab, so technicians have a single page to enable, disable, or change agent deployments for a client. For example, a tab named **Software Deployments** under **Organization Dashboard > Custom**. Name and organize it according to `<your standards and guidelines>`.

## Agent Management Script

1. Create a new script from `agent-management-framework-template.ps1`.
2. Name it per `<your standards and guidelines>`, e.g. `<App Name> Agent Management`, followed by the platform when you maintain more than one (`<App Name> Agent Management - Windows`, `<App Name> Agent Management - macOS`).
3. Add a description and categories per `<your standards and guidelines>` (e.g. a **Software** category).
4. Add a script variable:

    | Setting | Value |
    | --- | --- |
    | Type | Dropdown |
    | Name | Manual Override |
    | Options | `Install`, `Reinstall`, `Uninstall`, `Uninstall and Prevent Reinstallation` |
    | Mandatory | **No** - when unset, the script follows the Deployment Behavior field |

5. Set the variables at the top of the script:
    - `$env:agentDisplayName` - used only for logging.
    - `$env:agentServiceName` - the Windows service *Name*, not its Display Name.
    - `$env:deploymentBehaviorCustomFieldName` - the Deployment Behavior field.
6. Read any other required fields (tokens, IDs) at the top of the script with `Get-NinjaProperty`.
7. Add the install and uninstall logic in their functions.
8. Add app-specific Manual Override options if needed (e.g. Forceful Uninstall, Upgrade, Install VDI Only, Hide Tray Icon). Keep the four standard options so technicians get the same choices for every agent.

For macOS/Linux, see [macOS and Linux Scripts](#macos-and-linux-scripts).

## Toolkit Script (optional)

A *toolkit* script handles ancillary actions on an agent that is **already installed** - restarting the service, changing a setting, gathering diagnostic logs. Keeping these out of the management script keeps the lifecycle logic clean.

1. Create a new script from `agent-toolkit-template.ps1`.
2. Name it per `<your standards and guidelines>`, e.g. `<App Name> Toolkit`.
3. Add a description and categories per `<your standards and guidelines>` (e.g. a **Software** category).
4. Add a script variable:

    | Setting | Value |
    | --- | --- |
    | Type | Dropdown |
    | Name | Action |
    | Options | One per action, e.g. `Restart Service`, `Apply Configuration`, `Gather Diagnostics` |
    | Mandatory | Consider **Yes** - unlike the management script there is no fallback, so an unset action just errors out |

5. Set `$env:agentDisplayName`, `$env:agentServiceName`, and `$env:logDirectory` for the app and your standards.
6. Add one function per action and wire it into the `switch` at the bottom. Switch labels must **exactly** match the dropdown options.
7. Remove example actions you don't need and add your own (registry/config changes, cache clears, re-registration, service control).
8. Read any required fields at the top with `Get-NinjaProperty`, as in the management script.

## Dynamic Policies

Each agent gets its own policies, applied only to devices whose Deployment Behavior for that agent is `Install` or `Uninstall`, instead of adding every agent's conditions to the base policies.

### 1. Target Rule

Create one Target Rule per agent.

| Setting | Value |
| --- | --- |
| Name | e.g. `Agent Deployment: <App Name> Deployment Target` |
| Targets | All organizations/locations |
| Rules (match **any**) | `<App Name> Deployment Behavior` - Equals - `Install`<br>`<App Name> Deployment Behavior` - Equals - `Uninstall` |

> **Why not "Not Equals - No Action"?** A blank (unset) field also satisfies it, which would pull every device into the agent's policies. Matching the values you want avoids that.
>
> This guidance may change once NinjaOne adds Exists / Doesn't Exist options for custom field rules, which would make it possible to target "set and not No Action" directly.

### 2. Policies

Create the agent's policies, one per device role - at minimum one for Windows Workstations and one for Windows Servers. For example:

- `Agent Management: <App Name> - Workstations`
- `Agent Management: <App Name> - Servers`

### 3. Compound Conditions

Add these to each policy.

**Installation** - e.g. `Agent Deployment: <App Name>`

| Setting | Value |
| --- | --- |
| Trigger | When **all** conditions are met:<br>Custom Field: `<App Name> Deployment Behavior` - Equals - `Install`<br>Windows Service: `<App service>` - Any - Doesn't exist (or Software - Doesn't exist, depending on the agent) |
| Automation | The Agent Management script, with **no** variables set |
| Auto reset when no longer met | Always checked |
| Auto reset after X hours | Fully clears the condition - use it to retry failed installs automatically |
| Run every X hours | How often the trigger is re-evaluated. If the condition is still triggered, automations don't re-run until it is cleared/reset. |
| Minimum uptime | About 10 minutes |
| Notifications | Usually none |

**Removal** - e.g. `Agent Removal: <App Name>`

Same settings as Installation, with the checks inverted: Deployment Behavior Equals `Uninstall` **and** the service/software exists.

**Monitoring** (as needed)

Add further conditions and automations for agent health, e.g. Deployment Behavior is `Install` and the service exists but is stopped → run the "Start or Stop - Windows Service" automation.

### 4. Assign

Go to **Target Rule Assignments** and assign the Workstation and Server policies to the agent's Target Rule.

### Mac and Linux

If your tenant does not yet support Dynamic Policies for these platforms, add the same compound conditions to your Mac/Linux (Workstation/Server) base policies instead.

## Groups (optional)

Create device groups based on the Deployment Behavior field values, for automations, APIs, and reporting. For example:

- `Agent: <App Name> Should Be Installed`
- `Agent: <App Name> Should Be Removed`

## Reference

### Override Hierarchy

Values apply in this order - the last level with a value wins:

1. System (global default, if configured)
2. Organization
3. Location
4. Device (highest priority)

- Org settings should be the main control point for values that vary by client.
- Use [System-level fields](#system-level-fields) for truly global values instead of setting the same value on every organization.
- Use Location and Device overrides sparingly. Most environments should rely on System-level global values, Org-level defaults, few Location exceptions, and rare Device overrides (such as those created by Uninstall and Prevent Reinstallation).

### Manual Override Behavior

- Manual Override lets a technician force an action regardless of the Deployment Behavior field.
- It is a one-time run. Policies resume normal behavior afterwards.
- When blank, the script follows the Deployment Behavior field - this is how policies run it.
- **Uninstall and Prevent Reinstallation** removes the agent and sets the device-level Deployment Behavior to `No Action`, creating a device-level exception so policy won't reinstall it.

### macOS and Linux Scripts

- Use a separate Bash script per platform that mirrors the Windows install/uninstall/reinstall logic and Manual Override options.
- On macOS, `ninjarmm-cli get <dropdown field>` returns the option GUID rather than its name (unlike `Get-NinjaProperty` on Windows). Map the GUID to the name yourself, e.g. with `ninjarmm-cli options <field>`.
- Target macOS's built-in bash 3.2 (avoid bash 4+ features) so the script runs without Homebrew.
- Agents that need macOS privacy/system approvals (Full Disk Access, system extensions, content filters) should have a PPPC/TCC configuration profile deployed through your MDM before or alongside the agent, so users never see the prompts. Link the profile in each agent's documentation.

### Agent Identity Fields (optional)

Gather agent identity values (e.g. agent ID/UUID, management console, account/org keys) into read-only Device fields with a small scheduled script. This makes it easier to spot agents registered to the wrong tenant (e.g. leftovers from a previous provider) and to drive API-based actions such as authenticated uninstalls.

### Hosting Files in Azure Blob Storage (optional)

For agents that need private installers/config files, or toolkit actions that upload logs/results to one place, see [Azure Blob Hosting](Azure%20Blob%20Hosting/readme.md).
