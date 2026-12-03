$pimOwnerRoleDefinitionGuid = '8e3af657-a8ff-443c-a75c-2fe8c4bcb635'

function Get-PimSignedInPrincipal {
    param([Parameter(Mandatory = $true)] [object] $Account)

    $arguments = @(
        'ad', 'signed-in-user', 'show',
        '--query', '{id:id,displayName:displayName,userPrincipalName:userPrincipalName}'
    )

    try {
        return Invoke-AzJson -Arguments $arguments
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
        return Invoke-AzJson -Arguments $arguments
    }
}

function Test-PimSubscriptionOwner {
    param(
        [Parameter(Mandatory = $true)] [string] $SubscriptionId,
        [Parameter(Mandatory = $true)] [string] $PrincipalId
    )

    try {
        $assignments = @(Invoke-AzJson -Arguments @(
            'role', 'assignment', 'list',
            '--assignee-object-id', $PrincipalId,
            '--scope', "/subscriptions/$SubscriptionId",
            '--include-groups',
            '--include-inherited',
            '--fill-principal-name', 'false'
        ))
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
    $eligibilityResponse = Invoke-AzJson -Arguments @(
        'rest',
        '--method', 'get',
        '--url', "https://management.azure.com$subscriptionScope/providers/Microsoft.Authorization/roleEligibilityScheduleInstances?api-version=2020-10-01",
        '--url-parameters', '$filter=asTarget()'
    )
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
        $activation = Invoke-AzRestJson -Method 'put' -Url $requestUrl -Body $requestBody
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
            $activation = Invoke-AzJson -Arguments @(
                'rest',
                '--method', 'get',
                '--url', $requestUrl
            )
        }
        catch {
            if ($_.Exception.Message -notmatch 'NotFound|Not Found|RoleAssignmentScheduleRequestNotFound') {
                throw
            }
        }
    }

    throw "PIM Owner activation request '$requestId' did not become effective within 10 minutes. Last status: '$($activation.properties.status)'."
}
