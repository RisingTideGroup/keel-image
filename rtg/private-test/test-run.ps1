# One run of keel-private-test.ps1 with the stand-ins of test.sh. Prints ERROR: ... if it fails.
param([string]$Image, [string]$Password = 'pat', [switch]$Utf8Console)
if ($Utf8Console) { [Console]::InputEncoding = New-Object Text.UTF8Encoding $true; [Console]::OutputEncoding = [Console]::InputEncoding }
. (Join-Path $PSScriptRoot keel-private-test.ps1) -Image $Image -GitHubUser me
$RegistryHost = 'localhost:5001'; $RegistryUrl = 'http://127.0.0.1:5001'
function Get-KeelLog { Get-Content -Raw keel.log } # there is no kubelet to ask
function Read-Host($Prompt, [switch]$AsSecureString) {
    Write-Host "? $Prompt"
    if ($AsSecureString) { ConvertTo-SecureString $Password -AsPlainText -Force } else { 'y' }
}
# Polls every 20 seconds instead of 5 minutes.
Set-Item function:Get-TestYaml ([scriptblock]::Create((${function:Get-TestYaml}.ToString() -replace '@every 5m', '@every 20s')))
Write-Host "PowerShell $($PSVersionTable.PSVersion), console $([Console]::InputEncoding.WebName)"
try { Start-Test } catch { Write-Host "ERROR: $($_.Exception.Message)" }
