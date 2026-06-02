<#
.SYNOPSIS
  Reverses setup.ps1: deletes the Fabric workspace, the IAM role, and
  (optionally) the OIDC provider in the target AWS account.

.NOTES
  The S3 bucket is left alone -- you created it out of band.
#>
[CmdletBinding()]
param(
    [string]$WorkspaceName = 'aws_federation_demo',
    [Parameter(Mandatory)] [string]$AwsAccountId,
    [string]$RoleName      = 'FabricUser-OIDC',
    [switch]$DeleteOidcProvider
)

$ErrorActionPreference = 'Stop'
$FabricBase = 'https://api.fabric.microsoft.com'

Write-Host "==> Deleting Fabric workspace: $WorkspaceName"
$tok  = az account get-access-token --resource $FabricBase --query accessToken -o tsv
$hdrs = @{ Authorization = "Bearer $tok" }
$ws   = (Invoke-RestMethod -Uri "$FabricBase/v1/workspaces" -Headers $hdrs).value |
        Where-Object displayName -eq $WorkspaceName
if ($ws) {
    Invoke-RestMethod -Uri "$FabricBase/v1/workspaces/$($ws.id)" -Method Delete -Headers $hdrs | Out-Null
    Write-Host "  deleted $($ws.id)"
} else { Write-Host "  not found" }

Write-Host "==> Deleting IAM role: $RoleName"
$attached = aws iam list-role-policies --role-name $RoleName --query 'PolicyNames' --output text 2>$null
if ($LASTEXITCODE -eq 0) {
    foreach ($p in ($attached -split "\s+")) {
        if ($p) { aws iam delete-role-policy --role-name $RoleName --policy-name $p }
    }
    aws iam delete-role --role-name $RoleName | Out-Null
    Write-Host "  deleted"
} else { Write-Host "  not found" }

if ($DeleteOidcProvider) {
    Write-Host "==> Deleting OIDC providers for sts.windows.net"
    $tid = az account show --query tenantId -o tsv
    $arn = "arn:aws:iam::${AwsAccountId}:oidc-provider/sts.windows.net/$tid/"
    aws iam delete-open-id-connect-provider --open-id-connect-provider-arn $arn 2>&1 | Out-Null
    Write-Host "  deleted (or did not exist)"
} else {
    Write-Host "==> Leaving OIDC provider in place (use -DeleteOidcProvider to remove)"
}

Write-Host ""
Write-Host "Teardown complete. The S3 bucket was not touched."
