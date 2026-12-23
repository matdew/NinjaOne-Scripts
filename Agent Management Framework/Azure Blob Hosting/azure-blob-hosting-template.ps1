<#
.SYNOPSIS
    Helpers for downloading/uploading files to a private Azure Blob Storage account from NinjaOne scripts.
.DESCRIPTION
    Appends a SAS token, stored in a System-level NinjaOne Secure custom field, to blob URLs
    that match your storage account FQDN. URLs pointing anywhere else are returned unchanged,
    so the same helper works for both private and public sources.

    Copy the functions you need into your agent management / toolkit scripts.
.NOTES
    - The SAS custom field value must include the leading '?' (e.g. ?sv=2022-11-02&ss=b&...).
    - Secure fields only resolve during an automation run. Running interactively returns an error.
    - Never log the authenticated URL - only the URL without the token.
#>

$env:storageFqdn = '<yourstorageaccount>.blob.core.windows.net' # Your blob storage account FQDN.
$env:sasFieldName = 'azurestoragesas' # NinjaOne Secure custom field containing the SAS token.

#region Helpers
# Appends the SAS token only when the URL matches the storage account FQDN; returns any other URL unchanged.
function Get-SasAuthenticatedUrl {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]$Url, # Full https:// URL to the blob, with no query string.

        [Parameter()]
        [string]$StorageFqdn = $env:storageFqdn,

        [Parameter()]
        [string]$SasFieldName = $env:sasFieldName
    )

    # Only send the token to the storage account itself, over HTTPS. Compare the parsed host exactly,
    # so a URL that merely contains the FQDN (e.g. in a path or query string) never receives the token.
    $parsedUrl = $null
    if (-not [uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$parsedUrl) -or
        $parsedUrl.Scheme -ne 'https' -or
        $parsedUrl.Host -ne $StorageFqdn) {
        return $Url
    }

    # -ErrorAction SilentlyContinue avoids Get-NinjaProperty's stderr becoming a terminating error under 'Stop'.
    $sasToken = Get-NinjaProperty -Name $SasFieldName -Type Secure -ErrorAction SilentlyContinue

    if ([string]::IsNullOrWhiteSpace($sasToken)) {
        throw "URL requires a SAS token but the '$SasFieldName' secure field is empty."
    }

    return "$Url$sasToken"
}

# Resolves the authenticated URL and downloads it in one call.
function Invoke-SasAuthenticatedDownload {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]$Url,

        [Parameter(Mandatory)]
        [string]$DestinationPath,

        [Parameter()]
        [string]$StorageFqdn = $env:storageFqdn,

        [Parameter()]
        [string]$SasFieldName = $env:sasFieldName
    )

    $downloadUrl = Get-SasAuthenticatedUrl -Url $Url -StorageFqdn $StorageFqdn -SasFieldName $SasFieldName
    Invoke-WebRequest -Uri $downloadUrl -OutFile $DestinationPath -UseBasicParsing
}

# Uploads (PUTs) a local file to a blob. Overwrites the blob if the name already exists.
function Send-FileToAzureBlob {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]$FilePath,

        [Parameter(Mandatory)]
        [string]$ContainerName,

        [Parameter(Mandatory)]
        [string]$BlobName,

        [Parameter()]
        [string]$ContentType = 'application/octet-stream',

        [Parameter()]
        [string]$StorageFqdn = $env:storageFqdn,

        [Parameter()]
        [string]$SasFieldName = $env:sasFieldName
    )

    if (-not (Test-Path -LiteralPath $FilePath -PathType Leaf)) {
        throw "File not found: $FilePath"
    }

    $blobUrl = "https://$StorageFqdn/$ContainerName/$BlobName"
    $uploadUrl = Get-SasAuthenticatedUrl -Url $blobUrl -StorageFqdn $StorageFqdn -SasFieldName $SasFieldName

    $headers = @{
        'x-ms-blob-type' = 'BlockBlob'
        'x-ms-version'   = '2025-07-05'
    }

    Invoke-WebRequest -Uri $uploadUrl -Method Put -Headers $headers -InFile $FilePath -ContentType $ContentType -UseBasicParsing -ErrorAction Stop | Out-Null
    return $BlobName
}
#endregion

#region Examples
<# Download a config file
Invoke-SasAuthenticatedDownload `
    -Url "https://$env:storageFqdn/configs/agentconfig.xml" `
    -DestinationPath 'C:\ProgramData\<Vendor>\agentconfig.xml'
#>

<# Upload results - prefix the blob name with the computer name and/or a timestamp so devices don't overwrite each other.
$filePath = 'C:\ProgramData\AgentToolkit\results.csv'
$blobName = "results/$($env:COMPUTERNAME)-$(Get-Date -Format 'yyyyMMdd-HHmmss').csv"
Send-FileToAzureBlob -FilePath $filePath -ContainerName 'logs' -BlobName $blobName -ContentType 'text/csv'
#>
#endregion
