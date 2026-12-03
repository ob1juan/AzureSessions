$scriptPath = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'Initialize-ArcBoxSqlAvailabilityGroup.ps1'
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors) { throw ($parseErrors -join "`n") }
$healthFunction = $ast.Find({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Test-ArcBoxAgReplicaState'
}, $true)
. ([scriptblock]::Create($healthFunction.Extent.Text))

Describe 'SQL availability-group completion gate' {
    BeforeEach {
        $script:rows = @(
            foreach ($database in @('ArcBoxDemo', 'AdventureWorksLT2022')) {
                [pscustomobject]@{
                    database_name = $database
                    role_desc = 'SECONDARY'
                    operational_state_desc = 'ONLINE'
                    connected_state_desc = 'CONNECTED'
                    database_state_desc = 'ONLINE'
                    synchronization_state_desc = 'SYNCHRONIZED'
                    synchronization_health_desc = 'HEALTHY'
                    is_suspended = 0
                }
            }
        )
        $script:databases = @('ArcBoxDemo', 'AdventureWorksLT2022')
    }

    It 'accepts only a healthy, online, synchronized secondary for both databases' {
        Test-ArcBoxAgReplicaState -Rows $rows -Databases $databases -Role SECONDARY | Should Be $true
    }

    It 'rejects a database still seeding or catching up' {
        $rows[1].synchronization_state_desc = 'SYNCHRONIZING'
        Test-ArcBoxAgReplicaState -Rows $rows -Databases $databases -Role SECONDARY | Should Be $false
    }

    It 'rejects an unavailable or unhealthy replica even when a database says synchronized' {
        foreach ($property in @('operational_state_desc', 'connected_state_desc', 'database_state_desc', 'synchronization_health_desc')) {
            $saved = $rows[0].$property
            $rows[0].$property = 'UNHEALTHY'
            Test-ArcBoxAgReplicaState -Rows $rows -Databases $databases -Role SECONDARY | Should Be $false
            $rows[0].$property = $saved
        }
    }

    It 'rejects suspended data movement' {
        $rows[0].is_suspended = 1
        Test-ArcBoxAgReplicaState -Rows $rows -Databases $databases -Role SECONDARY | Should Be $false
    }

    It 'rejects missing databases and duplicate rows' {
        Test-ArcBoxAgReplicaState -Rows @($rows[0]) -Databases $databases -Role SECONDARY | Should Be $false
        Test-ArcBoxAgReplicaState -Rows @($rows[0], $rows[0]) -Databases $databases -Role SECONDARY | Should Be $false
    }

    It 'rejects unexpected replica roles rather than forcing failback' {
        Test-ArcBoxAgReplicaState -Rows $rows -Databases $databases -Role PRIMARY | Should Be $false
    }
}
