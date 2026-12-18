function Get-DatadogWifBearerToken {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]$DatadogSite,
        [Parameter(Mandatory)]
        [string]$Audience,
        [string]$ClientId = ""
    )
    $encodedAud = [System.Uri]::EscapeDataString($Audience)
    $imdsUri = "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=${encodedAud}"
    if ($ClientId) {
        $encodedCid = [System.Uri]::EscapeDataString($ClientId)
        $imdsUri = "${imdsUri}&client_id=${encodedCid}"
    }
    $imdsResp = Invoke-RestMethod -Method GET -Uri $imdsUri -Headers @{ "Metadata" = "true" }
    $jwt = $imdsResp.access_token
    if (-not $jwt) {
        throw "Failed to obtain Azure Managed Identity JWT from IMDS"
    }
    $exchangeResp = Invoke-RestMethod -Method POST -Uri "https://api.${DatadogSite}/api/v2/delegated-token" -Headers @{
        "Authorization"  = "Delegated oidc-${jwt}"
        "Accept"         = "application/vnd.api+json"
        "Dd-Call-Source" = "arm-agentless-wif"
    } -MaximumRedirection 0
    $token = $exchangeResp.data.attributes.access_token
    if (-not $token) {
        throw "Datadog WIF delegated-token exchange returned no access_token"
    }
    return $token
}

function Set-AzureAgentlessOptions {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory, ValueFromPipeline)]
        [Guid[]]$Subscriptions,
        [Parameter(Mandatory)]
        [string]$DatadogSite,
        [string]$AuthMode = "api_keys",
        [string]$APIKey = "",
        [string]$ApplicationKey = "",
        [string]$WifAudience = "",
        [string]$ClientId = ""
    )
    begin {
        $url = "https://api.${DatadogSite}/api/v2/agentless_scanning/accounts/azure"
        if ($AuthMode -eq "wif") {
            $bearer = Get-DatadogWifBearerToken -DatadogSite $DatadogSite -Audience $WifAudience -ClientId $ClientId
            $headers = @{
                "Content-Type"   = "application/vnd.api+json"
                "Authorization"  = "Bearer ${bearer}"
                "Dd-Call-Source" = "arm-agentless-wif"
            }
        }
        else {
            if ($APIKey -notmatch "^[0-9a-f]{32}$") { throw "Invalid Datadog API key format" }
            if ($ApplicationKey -notmatch "^([0-9a-f]{40}|ddapp_[a-zA-Z0-9]{34})$") { throw "Invalid Datadog Application key format" }
            $headers = @{
                "Content-Type"       = "application/vnd.api+json"
                "DD-API-KEY"         = $APIKey
                "DD-APPLICATION-KEY" = $ApplicationKey
                "Dd-Call-Source"     = "arm-agentless"
            }
        }
    }
    process {
        $subscription_id = $_.ToString()
        $body = @{
            "data" = @{
                "id"         = $subscription_id
                "type"       = "azure_scan_options"
                "attributes" = @{
                    "vuln_containers_os" = $true
                    "vuln_host_os"       = $true
                }
            }
        } | ConvertTo-Json

        $result = Invoke-RestMethod -Method POST -Uri $url -Headers $headers -Body $body -SkipHttpErrorCheck -StatusCodeVariable status
        if ($status -eq 409) {
            # Subscription already exists; update it instead
            $result = Invoke-RestMethod -Method PATCH -Uri "${url}/${subscription_id}" -Headers $headers -Body $body -SkipHttpErrorCheck -StatusCodeVariable status
        }
        if ($status -ge 200 -and $status -lt 300) {
            Write-Output "Successfully enabled Agentless Scanning for subscription ${subscription_id}"
        }
        else {
            Write-Error "Failed to enable Agentless Scanning for subscription ${subscription_id}: $(ConvertTo-Json -Compress $result)"
        }
    }
}

function Convert-ScopeToSubscriptionId {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory, ValueFromPipeline)]
        [string[]]$Scopes
    )
    process {
        $scope = $_.Trim()
        if ($scope -match '^/subscriptions/([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})(/|$)') {
            return $Matches[1]
        }
        Write-Warning "Ignoring scope: $scope"
    }
}

$authMode = if ($env:DD_AUTH_MODE) { $env:DD_AUTH_MODE } else { "api_keys" }

${env:SCAN_SCOPES} |
ConvertFrom-Json |
Convert-ScopeToSubscriptionId |
Sort-Object |
Get-Unique |
Set-AzureAgentlessOptions `
    -AuthMode $authMode `
    -APIKey "${env:DD_API_KEY}" `
    -ApplicationKey "${env:DD_APP_KEY}" `
    -WifAudience "${env:DD_WIF_AUDIENCE}" `
    -ClientId "${env:AZURE_CLIENT_ID}" `
    -DatadogSite ${env:DD_SITE}
