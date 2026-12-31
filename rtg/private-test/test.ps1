# Tests keel-private-test.ps1 with the real clipboard and registry.py in place of GHCR: test.ps1 [-FakeClipboard]
# Pasting into Headlamp and Keel itself are not part of this test.
param([switch]$FakeClipboard) # for a machine without one
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot keel-private-test.ps1)
$RegistryHost = 'localhost:5001'; $RegistryUrl = 'http://127.0.0.1:5001'; $NoticeSeconds = 1; $GitHubUser = 'me'
$work = Join-Path ([IO.Path]::GetTempPath()) "keel-test-$PID"; $null = New-Item -ItemType Directory $work
$python = @('python3', 'python' | Where-Object { Get-Command $_ -CommandType Application -ErrorAction SilentlyContinue })[0]
if ($env:OS -eq 'Windows_NT') { $python = 'python' } # python3 can be the Store's placeholder
$registry = Start-Process $python -ArgumentList "`"$(Join-Path $PSScriptRoot registry.py)`"", "`"$work`"" -PassThru -NoNewWindow -RedirectStandardOutput "$work/out.log" -RedirectStandardError "$work/err.log"
if ($FakeClipboard) {
    function Set-Clipboard($Value) { $script:clip = $Value }
    function Get-Clipboard([switch]$Raw) { $script:clip }
}
$password = 'pat'; $pasted = ''
function Read-Host($Prompt, [switch]$AsSecureString) {
    if ($AsSecureString) { return ConvertTo-SecureString $script:password -AsPlainText -Force }
    $script:pasted = "$(Get-Clipboard -Raw)" # what the person would paste into Headlamp now
    $script:first = [IO.File]::ReadAllText(@(Get-ChildItem $work -Filter 'keel-test-*')[0].FullName)
}
function Assert($What, $Ok) { if (-not $Ok) { throw "FAILED: $What" }; Write-Host "ok  $What" }
function Throws($What, $Name, $Like) {
    $m = ''; try { $Image = $Name; Start-Test } catch { $m = $_.Exception.Message }
    Assert "$What ('$m')" ($m -like "*$Like*")
}
try {
    Write-Host "PowerShell $($PSVersionTable.PSVersion)"
    for ($i = 0; $i -lt 40; $i++) { try { $null = Invoke-WebRequest "$RegistryUrl/token?scope=acme/pub" -UseBasicParsing; break } catch { Start-Sleep -Milliseconds 500 } }
    Throws 'a public image is refused' localhost:5001/acme/pub:main 'is public'
    Throws 'an image without a tag is refused' localhost:5001/acme/app 'is not like'
    Throws 'a missing tag is reported' localhost:5001/acme/app:nope 'HTTP 404'
    $password = 'bad'; Throws 'a wrong token is reported' localhost:5001/acme/app:main 'refused the login (HTTP 403)'; $password = 'pat'
    Assert 'a refused run writes no tag' (-not (Get-ChildItem $work -Filter 'keel-test-*'))

    $Image = 'localhost:5001/acme/app:main'
    Start-Test
    $tags = @(Get-ChildItem $work -Filter 'keel-test-*')
    Assert 'one throwaway tag' ($tags.Count -eq 1)
    Assert 'the tag moved to a new digest' ($first -like 'sha256:*' -and [IO.File]::ReadAllText($tags[0].FullName) -ne $first)
    Assert 'the YAML names the tag' ($pasted -match "image: localhost:5001/acme/app:$($tags[0].Name)\r?\n")
    $null = $pasted -match '\.dockerconfigjson: (\S+)'
    $login = ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Matches[1])) | ConvertFrom-Json).auths.'localhost:5001'
    Assert 'the YAML holds the login' ($login.username -eq 'me' -and $login.password -eq 'pat')
    Assert 'the clipboard is cleared' (-not "$(Get-Clipboard -Raw)".Trim())
    Write-Host 'ALL PASSED'
} finally { Stop-Process -Id $registry.Id -ErrorAction SilentlyContinue }
