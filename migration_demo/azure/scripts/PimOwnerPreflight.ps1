$pimOwnerRoleDefinitionGuid = '8e3af657-a8ff-443c-a75c-2fe8c4bcb635'

function Test-PimTransientAzureCliError {
    param([Parameter(Mandatory = $true)] [string] $Message)

    return $Message -match 'Connection aborted|ConnectionError|RemoteDisconnected|Remote end closed|timed out|timeout|TooManyRequests|ServiceUnavailable|InternalServerError|\b429\b|\b502\b|\b503\b|\b504\b'
}

function Invoke-PimWithRetry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)] [scriptblock] $ScriptBlock,
        [Parameter(Mandatory = $true)] [string] $Operation,
        [int] $MaxAttempts = 5,
        [int] $InitialDelaySeconds = 2
    )

    $delaySeconds = $InitialDelaySeconds
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        try {
            return & $ScriptBlock
        }
        catch {
            if ($attempt -eq $MaxAttempts -or
                -not (Test-PimTransientAzureCliError -Message $_.Exception.Message)) {
                throw
            }

            Write-Warning "$Operation failed with a transient Azure CLI error (attempt $attempt of $MaxAttempts): $($_.Exception.Message)"
            Start-Sleep -Seconds $delaySeconds
            $delaySeconds = [Math]::Min($delaySeconds * 2, 30)
        }
    }
}

function ConvertFrom-PimAccessToken {
    param([Parameter(Mandatory = $true)] [string] $AccessToken)

    $tokenParts = $AccessToken.Split('.')
    if ($tokenParts.Count -lt 2) {
        return $null
    }

    $payload = $tokenParts[1].Replace('-', '+').Replace('_', '/')
    $payload = $payload.PadRight(
        $payload.Length + ((4 - ($payload.Length % 4)) % 4),
        '='
    )

    try {
        return [System.Text.Encoding]::UTF8.GetString(
            [System.Convert]::FromBase64String($payload)
        ) | ConvertFrom-Json
    }
    catch {
        Write-Verbose "The Azure CLI access token was not a decodable JWT: $($_.Exception.Message)"
        return $null
    }
}

function Get-PimPrincipalFromAccessToken {
    # ARM access tokens contain the signed-in principal's object ID and UPN, avoiding Microsoft Graph.
    $tokenResponse = Invoke-PimWithRetry `
        -Operation 'Read the signed-in Azure Resource Manager token' `
        -ScriptBlock {
            Invoke-AzJson -Arguments @(
                'account', 'get-access-token',
                '--resource-type', 'arm',
                '--query', '{accessToken:accessToken}'
            )
        }
    if ([string]::IsNullOrWhiteSpace($tokenResponse.accessToken)) {
        return $null
    }
    $claims = ConvertFrom-PimAccessToken -AccessToken $tokenResponse.accessToken
    if (-not $claims.oid) {
        return $null
    }

    $userPrincipalName = @(
        $claims.upn
        $claims.preferred_username
        $claims.unique_name
        $claims.appid
    ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -First 1
    $displayName = if (-not [string]::IsNullOrWhiteSpace($claims.name)) {
        $claims.name
    } else {
        $userPrincipalName
    }

    return [pscustomobject]@{
        id                = $claims.oid
        displayName       = $displayName
        userPrincipalName = $userPrincipalName
    }
}

function Get-PimSignedInPrincipal {
    param([Parameter(Mandatory = $true)] [object] $Account)

    $arguments = @(
        'ad', 'signed-in-user', 'show',
        '--query', '{id:id,displayName:displayName,userPrincipalName:userPrincipalName}'
    )

    try {
        $tokenPrincipal = Get-PimPrincipalFromAccessToken
        if ($null -ne $tokenPrincipal) {
            return $tokenPrincipal
        }
    }
    catch {
        Write-Warning "Unable to resolve the signed-in principal from the Azure Resource Manager token; falling back to Microsoft Graph: $($_.Exception.Message)"
    }

    try {
        return Invoke-PimWithRetry `
            -Operation 'Microsoft Graph signed-in user lookup' `
            -ScriptBlock { Invoke-AzJson -Arguments $arguments }
    }
    catch {
        if ($_.Exception.Message -notmatch 'InteractionRequired|TokenCreatedWithOutdatedPolicies') {
            throw
        }
        Write-Host 'Azure CLI authentication is stale. Starting interactive sign-in to refresh Conditional Access claims.'
        Invoke-AzCommand -Arguments @(
            'login',
            '--tenant', $Account.tenantId,
            '--scope', 'https://graph.microsoft.com//.default'
        )
        Invoke-AzCommand -Arguments @('account', 'set', '--subscription', $Account.id)

        try {
            $tokenPrincipal = Get-PimPrincipalFromAccessToken
            if ($null -ne $tokenPrincipal) {
                return $tokenPrincipal
            }
        }
        catch {
            Write-Warning "Unable to resolve the signed-in principal from the refreshed token; retrying Microsoft Graph: $($_.Exception.Message)"
        }

        return Invoke-PimWithRetry `
            -Operation 'Microsoft Graph signed-in user lookup after authentication refresh' `
            -ScriptBlock { Invoke-AzJson -Arguments $arguments }
    }
}

function Test-PimSubscriptionOwner {
    param(
        [Parameter(Mandatory = $true)] [string] $SubscriptionId,
        [Parameter(Mandatory = $true)] [string] $PrincipalId
    )

    try {
        $assignments = @(Invoke-PimWithRetry `
            -Operation 'Read subscription Owner assignments' `
            -ScriptBlock {
                Invoke-AzJson -Arguments @(
                    'role', 'assignment', 'list',
                    '--assignee-object-id', $PrincipalId,
                    '--scope', "/subscriptions/$SubscriptionId",
                    '--include-groups',
                    '--include-inherited',
                    '--fill-principal-name', 'false'
                )
            })
    }
    catch {
        if ($_.Exception.Message -match 'AuthorizationFailed|Forbidden|does not have authorization') {
            return $false
        }
        throw
    }

    return @($assignments | Where-Object {
        $_.roleDefinitionName -eq 'Owner' -or
        ($_.roleDefinitionId -and $_.roleDefinitionId.EndsWith(
            "/$pimOwnerRoleDefinitionGuid",
            [System.StringComparison]::OrdinalIgnoreCase
        ))
    }).Count -gt 0
}

function Assert-PimSubscriptionOwner {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)] [object] $Account,
        [Parameter(Mandatory = $true)] [string] $Justification
    )

    $principal = Get-PimSignedInPrincipal -Account $Account
    if (-not $principal.id) {
        throw 'Unable to determine the signed-in user object ID. PIM Owner activation requires an interactive user identity.'
    }

    if (Test-PimSubscriptionOwner -SubscriptionId $Account.id -PrincipalId $principal.id) {
        Write-Host "Subscription Owner access confirmed for '$($principal.userPrincipalName)'."
        return
    }

    Write-Host "Subscription Owner access is not active for '$($principal.userPrincipalName)'. Searching eligible PIM assignments."
    $subscriptionScope = "/subscriptions/$($Account.id)"
    $eligibilityResponse = Invoke-PimWithRetry `
        -Operation 'Read eligible PIM Owner assignments' `
        -ScriptBlock {
            Invoke-AzJson -Arguments @(
                'rest',
                '--method', 'get',
                '--url', "https://management.azure.com$subscriptionScope/providers/Microsoft.Authorization/roleEligibilityScheduleInstances?api-version=2020-10-01",
                '--url-parameters', '$filter=asTarget()'
            )
        }
    $ownerEligibility = @($eligibilityResponse.value | Where-Object {
        $_.properties.expandedProperties.roleDefinition.displayName -eq 'Owner' -or
        ($_.properties.roleDefinitionId -and
            $_.properties.roleDefinitionId.EndsWith(
                "/$pimOwnerRoleDefinitionGuid",
                [System.StringComparison]::OrdinalIgnoreCase
            ))
    })

    if ($ownerEligibility.Count -eq 0) {
        throw "The signed-in user is not an Owner and has no eligible PIM Owner assignment for subscription '$($Account.name)' ($($Account.id))."
    }

    $eligibility = @($ownerEligibility | Sort-Object @{
        Expression = {
            if ($_.properties.expandedProperties.principal.id -eq $principal.id -and
                $_.properties.memberType -ne 'Inherited') {
                0
            }
            else {
                1
            }
        }
    })[0]
    $activationScope = $eligibility.properties.scope
    $eligiblePrincipal = $eligibility.properties.expandedProperties.principal
    Write-Host "Eligible PIM Owner assignment found at '$activationScope' through '$($eligiblePrincipal.displayName)' ($($eligiblePrincipal.type))."
    $ownerRoleDefinitionId = if ($activationScope -like '/providers/Microsoft.Management/managementGroups/*') {
        "/providers/Microsoft.Authorization/roleDefinitions/$pimOwnerRoleDefinitionGuid"
    }
    else {
        "$activationScope/providers/Microsoft.Authorization/roleDefinitions/$pimOwnerRoleDefinitionGuid"
    }

    if (-not $PSCmdlet.ShouldProcess($activationScope, 'Activate eligible PIM Owner role for eight hours')) {
        if ($WhatIfPreference) {
            Write-Host 'Owner activation skipped because WhatIf is enabled.'
            return
        }
        throw 'Owner activation was cancelled.'
    }

    $requestId = [guid]::NewGuid().ToString()
    $requestUrl = "https://management.azure.com$activationScope/providers/Microsoft.Authorization/roleAssignmentScheduleRequests/$requestId`?api-version=2020-10-01"
    $requestBody = @{
        properties = @{
            principalId                       = $principal.id
            roleDefinitionId                 = $ownerRoleDefinitionId
            requestType                      = 'SelfActivate'
            linkedRoleEligibilityScheduleId  = $eligibility.properties.roleEligibilityScheduleId
            justification                    = $Justification
            scheduleInfo                     = @{
                startDateTime = [DateTimeOffset]::UtcNow.ToString('o')
                expiration    = @{
                    type     = 'AfterDuration'
                    duration = 'PT8H'
                }
            }
        }
    } | ConvertTo-Json -Depth 10 -Compress

    Write-Host "Activating PIM Owner for '$($principal.userPrincipalName)' on subscription '$($Account.name)'."
    try {
        $activation = Invoke-PimWithRetry `
            -Operation 'Activate the eligible PIM Owner assignment' `
            -ScriptBlock { Invoke-AzRestJson -Method 'put' -Url $requestUrl -Body $requestBody }
    }
    catch {
        if ($_.Exception.Message -notmatch 'RoleAssignmentExists|already exists') {
            throw
        }

        Write-Host 'PIM Owner activation already exists; waiting for it to become effective.'
        $activation = [pscustomobject]@{
            properties = [pscustomobject]@{
                status = 'Granted'
            }
        }
    }

    for ($attempt = 1; $attempt -le 120; $attempt++) {
        $status = $activation.properties.status
        if ($status -in @('Denied', 'Failed', 'Canceled', 'Revoked', 'TimedOut', 'PendingApproval')) {
            throw "PIM Owner activation request '$requestId' cannot complete automatically. Status: '$status'."
        }
        if ($status -in @('Granted', 'Provisioned') -and
            (Test-PimSubscriptionOwner -SubscriptionId $Account.id -PrincipalId $principal.id)) {
            Write-Host 'PIM Owner activation is effective.'
            return
        }

        Start-Sleep -Seconds 5
        try {
            $activation = Invoke-PimWithRetry `
                -Operation 'Read PIM Owner activation status' `
                -ScriptBlock {
                    Invoke-AzJson -Arguments @(
                        'rest',
                        '--method', 'get',
                        '--url', $requestUrl
                    )
                }
        }
        catch {
            if ($_.Exception.Message -notmatch 'NotFound|Not Found|RoleAssignmentScheduleRequestNotFound') {
                throw
            }
        }
    }

    throw "PIM Owner activation request '$requestId' did not become effective within 10 minutes. Last status: '$($activation.properties.status)'."
}
