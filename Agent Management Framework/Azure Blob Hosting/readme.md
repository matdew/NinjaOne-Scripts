# Hosting Files in Azure Blob Storage

Some agents need files that shouldn't be public - installers, config files, packages - and some toolkit actions need to send logs/results back to one place. Rather than leaving a storage account open, host the files in a private Azure Blob Storage account and have scripts add a SAS token, kept in a NinjaOne Secure custom field, to the blob URL.

Templates in this directory: azure-blob-hosting-template.ps1 (Windows) and azure-blob-hosting-template.sh (macOS/Linux). This is an optional companion to the [Agent Management Framework](../readme.md). Copy the helper functions you need into your agent management or toolkit script.

## How It Works

- The script passes a plain https:// blob URL (no query string) to the helper, for either a download (GET) or an upload (PUT).
- If the URL is https:// and its host is exactly your storage account FQDN, the helper reads the SAS token from the Secure field and appends it. The stored value starts with `?`, so it is a simple string append.
- Any other URL is returned unchanged, so the same helper works for public sources too.
- Windows reads the token with `Get-NinjaProperty`. macOS/Linux read it with `ninjarmm-cli get <field>`.

## Custom Field

- Name: azurestoragesas (or your naming convention)
- Type: Secure
- Inheritance: **System** level - one token for the whole fleet
- Permissions: Automations READ. Restrict Technician access to the roles that manage the storage account.
- Value: the full SAS query string, including the leading `?` (e.g. `?sv=...&ss=b&...`). Paste the token only, not a full URL.
- Reuse this one field for every script. Only add another field if you need a separate storage account or a different permission boundary.

## Generating the SAS Token

- In the Azure portal, open the storage account > Security + networking > Shared access signature.
- Allowed services: Blob. Allowed resource types: Container and Object.
- Permissions: only what your scripts need. Downloads need Read (sometimes List). Uploads also need Add, Create, and Write. Avoid Delete unless a script requires it.
- Allowed protocols: HTTPS only. Set a start and expiry date.
- Copy only the SAS token (starting with `?sv=`) into the Secure field.
- An account-level SAS lets one token cover multiple containers and both downloads and uploads. A container-level SAS is tighter if you only need one container.

## Uploading Files and Rotating the Token

- Azure Storage Explorer is usually the easiest way to browse containers, upload or replace files, and pull down uploaded logs. The portal also works (Storage account > Containers > Upload).
- Keep blob paths stable when replacing a file (e.g. re-upload agentconfig.xml to the same path) so scripts don't need to change.
- To rotate, generate a new SAS before the old one expires and update the Secure field. Scripts read the token at runtime, so no script changes are needed, and the old token keeps working until it expires.
- Regenerating the storage account access keys invalidates every key-based SAS for that account at once. Use it for a suspected leak, and keep the account dedicated to NinjaOne automations so that doesn't break anything else.
- Track the expiry date in your documentation/password platform so rotation isn't missed.

## Gotchas

- Always pass `-ErrorAction SilentlyContinue` to `Get-NinjaProperty`. Under `$ErrorActionPreference = 'Stop'`, its stderr output can become a terminating error even when it succeeds.
- Secure fields only resolve during a real automation run. Running the script manually/interactively fails to read the token.
- Uploads overwrite an existing blob with the same name. Prefix blob names with the computer name and/or a timestamp so devices don't overwrite each other.
- Never log the authenticated URL - only log the URL without the token.
- To validate, run the consuming script on one test device and confirm the file downloads/uploads where expected and no token appears in the output.
