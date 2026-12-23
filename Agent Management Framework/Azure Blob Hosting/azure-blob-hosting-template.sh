#!/bin/bash
# Helpers for downloading/uploading files to a private Azure Blob Storage account from
# NinjaOne macOS/Linux scripts. Bash equivalent of azure-blob-hosting-template.ps1.
#
# Get-NinjaProperty is Windows-only, so the SAS token (stored in a System-level Secure
# custom field) is read via the agent CLI instead:
#   macOS: /Applications/NinjaRMMAgent/programdata/ninjarmm-cli
#   Linux: "$NINJA_DATA_PATH/ninjarmm-cli"  (or /opt/NinjaRMMAgent/programdata/ninjarmm-cli)
#
# Secure fields only resolve during an actual automation run; a manual/console run returns
# an empty value, so these helpers fail fast when the token is missing.
# Written for bash 3.2 (macOS built-in shell). Never logs the token or the authenticated URL.

# NINJA_CLI="$NINJA_DATA_PATH/ninjarmm-cli"                     # Linux
NINJA_CLI="/Applications/NinjaRMMAgent/programdata/ninjarmm-cli" # macOS
STORAGE_FQDN="<yourstorageaccount>.blob.core.windows.net"
SAS_FIELD_NAME="azurestoragesas"

# get_sas_authenticated_url URL
# Appends the SAS token to URL only when it is https:// and its host is exactly STORAGE_FQDN;
# other URLs are echoed unchanged. Returns non-zero (logging to stderr) if the token is
# required but empty.
get_sas_authenticated_url() {
    local url="$1"

    # Extract the host: drop the scheme, then path/query/fragment, userinfo and port.
    local host="${url#*://}"
    host="${host%%/*}"
    host="${host%%\?*}"
    host="${host%%#*}"
    host="${host##*@}"
    host="${host%%:*}"
    host="$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')"

    local expected_host
    expected_host="$(printf '%s' "$STORAGE_FQDN" | tr '[:upper:]' '[:lower:]')"

    local scheme
    scheme="$(printf '%s' "${url%%://*}" | tr '[:upper:]' '[:lower:]')"

    case "$scheme:$host" in
        "https:$expected_host")
            local sas_token
            sas_token="$("$NINJA_CLI" get "$SAS_FIELD_NAME" 2>/dev/null || true)"

            if [ -z "$sas_token" ]; then
                echo "URL requires a SAS token but the '$SAS_FIELD_NAME' secure field is empty." >&2
                return 1
            fi

            printf '%s%s' "$url" "$sas_token"
            ;;
        *)
            printf '%s' "$url"
            ;;
    esac
}

# invoke_sas_authenticated_download URL DESTINATION_PATH
# Resolves the authenticated URL and downloads it (curl, falling back to wget).
invoke_sas_authenticated_download() {
    local url="$1"
    local destination_path="$2"

    local download_url
    if ! download_url="$(get_sas_authenticated_url "$url")"; then
        return 1
    fi

    if command -v curl >/dev/null 2>&1; then
        curl -sS -L --fail --output "$destination_path" "$download_url"
    elif command -v wget >/dev/null 2>&1; then
        wget -q -O "$destination_path" "$download_url"
    else
        echo "Neither curl nor wget is available for download." >&2
        return 1
    fi
}

# send_file_to_azure_blob FILE_PATH CONTAINER_NAME BLOB_NAME [CONTENT_TYPE]
# Uploads (PUTs) a local file to a blob. Overwrites the blob if the name already exists.
send_file_to_azure_blob() {
    local file_path="$1"
    local container_name="$2"
    local blob_name="$3"
    local content_type="${4:-application/octet-stream}"

    if [ ! -f "$file_path" ]; then
        echo "File not found: $file_path" >&2
        return 1
    fi

    local upload_url
    if ! upload_url="$(get_sas_authenticated_url "https://$STORAGE_FQDN/$container_name/$blob_name")"; then
        return 1
    fi

    curl -sS -L --fail --request PUT \
        --header "x-ms-blob-type: BlockBlob" \
        --header "x-ms-version: 2025-07-05" \
        --header "Content-Type: $content_type" \
        --upload-file "$file_path" \
        "$upload_url"
}

# Download example
# invoke_sas_authenticated_download "https://$STORAGE_FQDN/configs/agentconfig.xml" "/tmp/agentconfig.xml"

# Upload example - prefix the blob name with the hostname and/or a timestamp so devices don't overwrite each other.
# file_path="/tmp/results.csv"
# blob_name="results/$(hostname -s)-$(date '+%Y%m%d-%H%M%S').csv"
# send_file_to_azure_blob "$file_path" "logs" "$blob_name" "text/csv"
