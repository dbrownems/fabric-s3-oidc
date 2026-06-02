<#
.SYNOPSIS
  Provisions Fabric workspace + lakehouse + notebook and AWS IAM OIDC + role
  so a Fabric notebook can assume an AWS IAM role using its Entra JWT
  (no AWS access keys, no Entra service-principal secrets).

.DESCRIPTION
  Idempotent. Safe to re-run; existing resources are reused.

  PREREQUISITES
    - You are logged into Az CLI as the user that will run the notebook
      interactively (this script reads your sub claim from a storage-aud
      token to lock down the IAM role's trust policy).
        az login --tenant <tenant>
    - AWS CLI is configured with admin-equivalent IAM creds for the target
      AWS account (the script creates an OIDC provider, IAM role, and
      attaches a managed policy).
    - The target S3 bucket already exists.

  WHAT IT DOES (per run)
    1. Reads your Entra claims (sub, oid, tenant, issuer) from a token.
    2. Creates the AWS OIDC provider for sts.windows.net/<tenant>/.
    3. Creates an IAM role with a trust policy bound to your sub.
    4. Attaches a least-privilege S3 RW policy scoped to one bucket.
    5. Creates the Fabric workspace (and assigns the requested capacity).
    6. Creates the lakehouse and provisions a workspace identity.
    7. Uploads notebook.ipynb with IDENTITY_TO_ROLE / S3_BUCKET filled in.

.PARAMETER WorkspaceName
.PARAMETER LakehouseName
.PARAMETER NotebookName
.PARAMETER CapacityName
.PARAMETER AwsAccountId
.PARAMETER AwsRegion
.PARAMETER S3BucketName
.PARAMETER RoleName
#>
[CmdletBinding()]
param(
    [string]$WorkspaceName  = 'aws_federation_demo',
    [string]$LakehouseName  = 'lh_aws_federation',
    [string]$NotebookName   = 'aws_s3_federation_test',
    [Parameter(Mandatory)] [string]$CapacityName,
    [Parameter(Mandatory)] [string]$AwsAccountId,
    [string]$AwsRegion      = 'us-west-2',
    [Parameter(Mandatory)] [string]$S3BucketName,
    [string]$RoleName       = 'FabricUser-OIDC'
)

$ErrorActionPreference = 'Stop'

$FabricBase = 'https://api.fabric.microsoft.com'
$StorageRes = 'https://storage.azure.com/'

# DigiCert Global Root G2 thumbprint -- used by sts.windows.net.
# AWS validates JWT signatures via JWKS now; the thumbprint is required at
# provider-creation time but is no longer the actual trust pivot.
$Thumbprint = 'DF3C24F9BFD666761B268073FE06D1CC8D4F82A4'

function Invoke-Fabric {
    param([string]$Method, [string]$Path, $Body)
    $tok  = az account get-access-token --resource $FabricBase --query accessToken -o tsv
    $hdrs = @{ Authorization = "Bearer $tok" }
    $args = @{ Uri = "$FabricBase$Path"; Method = $Method; Headers = $hdrs; SkipHttpErrorCheck = $true }
    if ($Body) { $args['Body'] = ($Body | ConvertTo-Json -Depth 20 -Compress); $hdrs['Content-Type'] = 'application/json' }
    $r = Invoke-WebRequest @args
    if ($r.StatusCode -eq 202) {
        $opId = $r.Headers['x-ms-operation-id']
        for ($i=0; $i -lt 60; $i++) {
            Start-Sleep 2
            $s = Invoke-RestMethod -Uri "$FabricBase/v1/operations/$opId" -Headers $hdrs
            if ($s.status -eq 'Succeeded') {
                try { return Invoke-RestMethod -Uri "$FabricBase/v1/operations/$opId/result" -Headers $hdrs } catch { return $null }
            }
            if ($s.status -eq 'Failed') { throw "LRO failed: $($s.error | ConvertTo-Json -Depth 5)" }
        }
        throw "LRO timeout: $opId"
    }
    if ($r.StatusCode -ge 400) { throw "HTTP $($r.StatusCode) $Method $Path`n$($r.Content)" }
    if ($r.Content) { return $r.Content | ConvertFrom-Json } else { return $null }
}

function Get-MyClaims {
    $tok = az account get-access-token --resource $StorageRes --query accessToken -o tsv
    $p = $tok.Split('.')[1]
    $p += '=' * ((4 - $p.Length % 4) % 4)
    $bytes = [Convert]::FromBase64String($p.Replace('-','+').Replace('_','/'))
    return [System.Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json
}

function Ensure-OidcProvider {
    param([string]$IssuerHost, [string]$IssuerPath, [string[]]$Audiences)
    $url   = "https://$IssuerHost$IssuerPath"
    $arn   = "arn:aws:iam::${AwsAccountId}:oidc-provider/$IssuerHost$IssuerPath"
    $arn   = $arn.TrimEnd('/') + '/'
    $found = aws iam list-open-id-connect-providers --query "OpenIDConnectProviderList[?contains(Arn,'$IssuerHost')].Arn" --output text 2>$null
    if ($found) {
        Write-Host "  OIDC provider exists: $found"
        # Make sure all required audiences are present
        $existing = aws iam get-open-id-connect-provider --open-id-connect-provider-arn $found --query 'ClientIDList' --output json | ConvertFrom-Json
        foreach ($a in $Audiences) {
            if ($existing -notcontains $a) {
                Write-Host "    + adding audience: $a"
                aws iam add-client-id-to-open-id-connect-provider --open-id-connect-provider-arn $found --client-id $a | Out-Null
            }
        }
        return $found
    }
    Write-Host "  Creating OIDC provider for $url"
    $audArgs = @(); foreach ($a in $Audiences) { $audArgs += @('--client-id-list', $a) }
    aws iam create-open-id-connect-provider `
        --url $url `
        --thumbprint-list $Thumbprint `
        @audArgs `
        --query 'OpenIDConnectProviderArn' --output text
}

function Ensure-IamRole {
    param([string]$Name, [hashtable]$TrustPolicy, [hashtable]$PermissionsPolicy)
    $trustJson = ($TrustPolicy | ConvertTo-Json -Depth 10 -Compress)
    $existing  = aws iam get-role --role-name $Name --query 'Role.Arn' --output text 2>$null
    if ($existing -and $LASTEXITCODE -eq 0) {
        Write-Host "  IAM role exists: $existing -- updating trust policy"
        $trustJson | Out-File trust-policy.json -Encoding ascii -NoNewline
        aws iam update-assume-role-policy --role-name $Name --policy-document file://trust-policy.json | Out-Null
        Remove-Item trust-policy.json
        $arn = $existing
    } else {
        Write-Host "  Creating IAM role: $Name"
        $trustJson | Out-File trust-policy.json -Encoding ascii -NoNewline
        $arn = aws iam create-role --role-name $Name --assume-role-policy-document file://trust-policy.json --query 'Role.Arn' --output text
        Remove-Item trust-policy.json
    }
    $permJson = ($PermissionsPolicy | ConvertTo-Json -Depth 10 -Compress)
    $permJson | Out-File permissions-policy.json -Encoding ascii -NoNewline
    aws iam put-role-policy --role-name $Name --policy-name "${Name}-inline" --policy-document file://permissions-policy.json | Out-Null
    Remove-Item permissions-policy.json
    return $arn
}

function Ensure-FabricWorkspace {
    param([string]$Name, [string]$CapId)
    $ws = (Invoke-Fabric -Method GET -Path '/v1/workspaces').value | Where-Object displayName -eq $Name
    if ($ws) {
        Write-Host "  Workspace exists: $($ws.id)"
        if ($ws.capacityId -ne $CapId) {
            Invoke-Fabric -Method POST -Path "/v1/workspaces/$($ws.id)/assignToCapacity" -Body @{ capacityId = $CapId } | Out-Null
        }
        return $ws.id
    }
    Write-Host "  Creating workspace: $Name"
    $w = Invoke-Fabric -Method POST -Path '/v1/workspaces' -Body @{ displayName = $Name; capacityId = $CapId }
    return $w.id
}

function Ensure-FabricItem {
    param([string]$WsId, [string]$ItemType, [string]$Name)
    $item = (Invoke-Fabric -Method GET -Path "/v1/workspaces/$WsId/items?type=$ItemType").value |
            Where-Object displayName -eq $Name
    if ($item) { Write-Host "  $ItemType exists: $($item.id)"; return $item.id }
    Write-Host "  Creating ${ItemType}: $Name"
    # Lakehouse must be created via its type-specific endpoint; the generic
    # /items endpoint returns FeatureNotAvailable for it.
    $endpoint = switch ($ItemType) {
        'Lakehouse' { "/v1/workspaces/$WsId/lakehouses" }
        'Notebook'  { "/v1/workspaces/$WsId/notebooks" }
        default     { "/v1/workspaces/$WsId/items" }
    }
    $body = if ($endpoint -like '*/items') {
        @{ displayName = $Name; type = $ItemType }
    } else {
        @{ displayName = $Name }
    }
    $r = Invoke-Fabric -Method POST -Path $endpoint -Body $body
    return $r.id
}

function Ensure-WorkspaceIdentity {
    param([string]$WsId)
    $ws = Invoke-Fabric -Method GET -Path "/v1/workspaces/$WsId"
    if ($ws.workspaceIdentity) {
        Write-Host "  Workspace identity exists: appId=$($ws.workspaceIdentity.applicationId)"
        return $ws.workspaceIdentity
    }
    Write-Host "  Provisioning workspace identity"
    Invoke-Fabric -Method POST -Path "/v1/workspaces/$WsId/provisionIdentity" -Body @{} | Out-Null
    $ws = Invoke-Fabric -Method GET -Path "/v1/workspaces/$WsId"
    return $ws.workspaceIdentity
}

function Update-NotebookDefinition {
    param([string]$WsId, [string]$NotebookId, [string]$LakehouseId, [string]$LakehouseName,
          [array]$Identities, [string]$RoleArn, [string]$Bucket, [string]$Region)
    $tpl = Get-Content -Raw (Join-Path $PSScriptRoot 'notebook.ipynb') | ConvertFrom-Json -Depth 20

    # inject lakehouse binding
    $tpl.metadata | Add-Member -NotePropertyName 'dependencies' -NotePropertyValue @{
        lakehouse = @{
            default_lakehouse                = $LakehouseId
            default_lakehouse_name           = $LakehouseName
            default_lakehouse_workspace_id   = $WsId
        }
    } -Force

    # inject IDENTITY_TO_ROLE map, bucket, region into the identity cell source
    $cell = $tpl.cells | Where-Object id -eq 'cell-identity'
    $src  = ($cell.source -join '')
    $entries = ($Identities | ForEach-Object {
        "    ('$($_.sub)', '$($_.idtyp)'): '$RoleArn',"
    }) -join "`n"
    $src  = $src -replace "IDENTITY_TO_ROLE = \{[^\}]*\}",
            "IDENTITY_TO_ROLE = {`n$entries`n}"
    $src  = $src -replace "AWS_REGION = '[^']*'",  "AWS_REGION = '$Region'"
    $src  = $src -replace "S3_BUCKET  = '[^']*'",  "S3_BUCKET  = '$Bucket'"
    # split back into per-line list
    $cell.source = ($src -split "(?<=\n)")

    $json = $tpl | ConvertTo-Json -Depth 20 -Compress
    [IO.File]::WriteAllText("$PSScriptRoot\nb-payload.json", $json)
    $b64  = [Convert]::ToBase64String([IO.File]::ReadAllBytes("$PSScriptRoot\nb-payload.json"))
    Remove-Item "$PSScriptRoot\nb-payload.json"
    Invoke-Fabric -Method POST -Path "/v1/workspaces/$WsId/items/$NotebookId/updateDefinition" -Body @{
        definition = @{
            format = 'ipynb'
            parts  = @(@{ path = 'notebook-content.ipynb'; payload = $b64; payloadType = 'InlineBase64' })
        }
    } | Out-Null
}

# -----------------------------------------------------------------------------
# Main
# -----------------------------------------------------------------------------
Write-Host "==> Reading caller identity"
$claims = Get-MyClaims
$tid    = $claims.tid
$issHost= 'sts.windows.net'
$issPath= "/$tid/"
Write-Host "  user oid : $($claims.oid)"
Write-Host "  user sub : $($claims.sub)"
Write-Host "  tenant id: $tid"

Write-Host "==> Ensuring AWS OIDC provider"
# Token's actual aud is no-slash; include both forms for safety.
$audiences = @('https://storage.azure.com', 'https://storage.azure.com/')
$oidcArn   = Ensure-OidcProvider -IssuerHost $issHost -IssuerPath $issPath -Audiences $audiences
Write-Host "  $oidcArn"

Write-Host "==> Resolving capacity"
$cap = (Invoke-Fabric -Method GET -Path '/v1/capacities').value | Where-Object displayName -eq $CapacityName
if (-not $cap) { throw "Capacity not found: $CapacityName" }
Write-Host "  $($cap.id)"

Write-Host "==> Ensuring Fabric workspace"
$wsId = Ensure-FabricWorkspace -Name $WorkspaceName -CapId $cap.id
Write-Host "  $wsId"

Write-Host "==> Ensuring workspace identity"
$wi = Ensure-WorkspaceIdentity -WsId $wsId
Write-Host "  appId=$($wi.applicationId)  servicePrincipalId=$($wi.servicePrincipalId)"

# Both identities that may run the notebook:
#   - the interactive user (idtyp=user, sub=opaque per-(user,app))
#   - the workspace identity when triggered via a pipeline w/ WI notebook
#     connection (idtyp=app, sub == servicePrincipalId / oid)
$identities = @(
    @{ sub = $claims.sub;                 idtyp = 'user' },
    @{ sub = $wi.servicePrincipalId;      idtyp = 'app'  }
)

Write-Host "==> Ensuring AWS IAM role"
$subValues = $identities | ForEach-Object { $_.sub }
$trust = @{
    Version   = '2012-10-17'
    Statement = @(@{
        Effect    = 'Allow'
        Principal = @{ Federated = $oidcArn }
        Action    = 'sts:AssumeRoleWithWebIdentity'
        Condition = @{
            StringEquals = @{
                "${issHost}${issPath}:aud" = 'https://storage.azure.com'
                "${issHost}${issPath}:sub" = @($subValues)
            }
        }
    })
}
$perm = @{
    Version   = '2012-10-17'
    Statement = @(
        @{
            Effect   = 'Allow'
            Action   = @('s3:GetObject','s3:PutObject','s3:DeleteObject')
            Resource = "arn:aws:s3:::$S3BucketName/*"
        },
        @{
            Effect   = 'Allow'
            Action   = @('s3:ListBucket','s3:GetBucketLocation')
            Resource = "arn:aws:s3:::$S3BucketName"
        }
    )
}
$roleArn = Ensure-IamRole -Name $RoleName -TrustPolicy $trust -PermissionsPolicy $perm
Write-Host "  $roleArn"

Write-Host "==> Ensuring lakehouse"
$lhId = Ensure-FabricItem -WsId $wsId -ItemType Lakehouse -Name $LakehouseName

Write-Host "==> Ensuring notebook"
$nbId = Ensure-FabricItem -WsId $wsId -ItemType Notebook -Name $NotebookName

Write-Host "==> Uploading notebook definition (IDENTITY_TO_ROLE, lakehouse binding)"
Update-NotebookDefinition -WsId $wsId -NotebookId $nbId -LakehouseId $lhId `
    -LakehouseName $LakehouseName -Identities $identities -RoleArn $roleArn `
    -Bucket $S3BucketName -Region $AwsRegion

Write-Host ""
Write-Host "=========================================="
Write-Host " SETUP COMPLETE"
Write-Host "=========================================="
Write-Host " Workspace : $WorkspaceName ($wsId)"
Write-Host " Lakehouse : $LakehouseName ($lhId)"
Write-Host " Notebook  : $NotebookName ($nbId)"
Write-Host " IAM role  : $roleArn"
Write-Host " S3 bucket : $S3BucketName ($AwsRegion)"
Write-Host ""
Write-Host " Next: open the notebook in Fabric and run the cells."
