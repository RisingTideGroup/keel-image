<#
.SYNOPSIS
Checks that Keel updates an app from a PRIVATE GHCR image, on a cluster you reach only through Headlamp.

.DESCRIPTION
This script talks to GHCR only, never to the cluster. It makes a throwaway tag of one of your
private images (keel-test-<time>, in the same package; your own tags are not touched) and puts
the test app's YAML, with its pull secret filled in, on the clipboard for you to paste into
Headlamp. When the app is on in Headlamp's Keel page, it moves the tag to a new digest, and
Keel should roll that out within 5 minutes.

Needs a classic GitHub token with write:packages (that includes read:packages), typed at a hidden
prompt. Give it a short expiry: it is also the test app's pull secret until you delete the namespace.
Works in Windows PowerShell 5.1 and PowerShell 7.
#>
[CmdletBinding()]
param(
    [string]$Image,                     # ghcr.io/<owner>/<app>:<tag>, private
    [string]$GitHubUser
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$RegistryHost = 'ghcr.io'
$RegistryUrl = 'https://ghcr.io'
$Ns = 'keel-test'
$App = 'private-app'
$NoticeSeconds = 90                     # Keel looks for new apps once a minute
$Accept = 'application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'

# One registry call. Returns status, type and the exact bytes; an HTTP error is a status, not an exception.
function Invoke-Registry($Method, $Path, $Headers, $Body, $Type) {
    $a = @{ Method = $Method; Uri = "$RegistryUrl$Path"; Headers = $Headers; UseBasicParsing = $true; TimeoutSec = 60 }
    if ($Body) { $a.Body = $Body; $a.ContentType = $Type }
    try { $r = Invoke-WebRequest @a } catch {
        $response = $_.Exception.Response
        if (-not $response) { throw "Cannot reach ${RegistryHost}: $($_.Exception.Message)" }
        return @{ Status = [int]$response.StatusCode }
    }
    @{ Status = [int]$r.StatusCode; Type = "$($r.Headers['Content-Type'])"; Bytes = $r.RawContentStream.ToArray() }
}

# Headers for the repository, with the token GHCR gives for the login (or for no login).
function Get-RegistryHeaders($Repository, $Actions, $User, $Password) {
    $h = @{}
    if ($User) { $h.Authorization = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("${User}:$Password")) }
    $r = Invoke-Registry GET "/token?service=ghcr.io&scope=repository:${Repository}:$Actions" $h
    if ($r.Status -ne 200) { return @{ Status = $r.Status } }
    @{ Status = 200; Headers = @{ Authorization = "Bearer $(([Text.Encoding]::UTF8.GetString($r.Bytes) | ConvertFrom-Json).token)"; Accept = $Accept } }
}

function Test-Private($Repository) {
    $login = Get-RegistryHeaders $Repository pull
    $status = $login.Status
    if ($status -eq 200) { $status = (Invoke-Registry GET "/v2/$Repository/tags/list" $login.Headers).Status }
    if ($status -eq 200) { return $false }
    if ($status -in 401, 403, 404) { return $true }
    throw "$RegistryHost answered HTTP $status when asked whether the image is public"
}

# Points $Tag at a copy of the manifest with $Blanks line breaks added at its end: the same image under a new digest.
function Set-TestTag($Repository, $User, $Password, $Manifest, $Tag, $Blanks) {
    [byte[]]$bytes = $Manifest.Bytes + (@([byte]10) * $Blanks)
    $login = Get-RegistryHeaders $Repository 'pull,push' $User $Password # GHCR's own token is short-lived
    $status = $login.Status
    if ($status -eq 200) { $status = (Invoke-Registry PUT "/v2/$Repository/manifests/$Tag" $login.Headers $bytes $Manifest.Type).Status }
    if ($status -ne 201) { throw "$RegistryHost refused the test tag (HTTP $status). Does the token have write:packages, and may this user write to the package?" }
    $sha = [Security.Cryptography.SHA256]::Create()
    ([BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-').ToLower()
}

function Get-TestYaml($TestImage, $User, $Password) {
    $auth = @{ auths = @{ $RegistryHost = @{ username = $User; password = $Password } } } | ConvertTo-Json -Depth 5 -Compress
    $auth = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($auth))
    @"
apiVersion: v1
kind: Secret
type: kubernetes.io/dockerconfigjson
metadata:
  name: ghcr-pull
  namespace: $Ns
data:
  .dockerconfigjson: $auth
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $App
  namespace: $Ns
spec:
  replicas: 1
  selector:
    matchLabels:
      app: $App
  template:
    metadata:
      labels:
        app: $App
    spec:
      automountServiceAccountToken: false
      imagePullSecrets:
        - name: ghcr-pull
      containers:
        - name: app
          image: $TestImage
          imagePullPolicy: Always
"@
}

function Start-Test {
    if (-not $Image) { $Image = "$(Read-Host 'Private image, such as ghcr.io/owner/app:tag')".Trim() }
    if ($Image -cnotmatch "^$([regex]::Escape($RegistryHost))/([a-z0-9._/-]+):([A-Za-z0-9._-]+)$") { throw "'$Image' is not like $RegistryHost/owner/app:tag (lower case, with a tag)" }
    $repository = $Matches[1]; $tag = $Matches[2]
    if (-not (Test-Private $repository)) { throw "$RegistryHost/$repository is public, so it would prove nothing. Pick a private image." }
    if (-not $GitHubUser) { $GitHubUser = "$(Read-Host 'GitHub user name')".Trim() }
    $secure = Read-Host 'Classic GitHub token with write:packages (hidden)' -AsSecureString
    $password = (New-Object Net.NetworkCredential '', $secure).Password.Trim()

    $login = Get-RegistryHeaders $repository pull $GitHubUser $password
    if ($login.Status -ne 200) { throw "$RegistryHost refused the login (HTTP $($login.Status))" }
    $manifest = Invoke-Registry GET "/v2/$repository/manifests/$tag" $login.Headers
    if ($manifest.Status -ne 200) { throw "Cannot read ${Image} (HTTP $($manifest.Status))" }
    $testTag = 'keel-test-' + (Get-Date).ToUniversalTime().ToString('yyyyMMddHHmmss')
    $old = Set-TestTag $repository $GitHubUser $password $manifest $testTag 1
    $yaml = Get-TestYaml "$RegistryHost/${repository}:$testTag" $GitHubUser $password
    Set-Clipboard -Value $yaml
    Write-Host @"

Made the throwaway tag $testTag. The app's YAML, with your token in it, is on the clipboard.

In Headlamp:
  1. Clusters > Namespaces > + (Create Namespace): $Ns
  2. Create (bottom left): click in the editor, Ctrl+A, Ctrl+V, Apply. Wait for "Applied ghcr-pull,$App".
  3. Auto-updates (Keel) > $Ns/$App > Turn on, and Turn on again in the dialog.
"@
    try { $null = Read-Host "`nPress Enter when $App shows On under Updated automatically" }
    finally { if ("$(Get-Clipboard -Raw)".Trim() -replace "`r" -eq ($yaml.Trim() -replace "`r")) { Set-Clipboard -Value ' ' } }

    Write-Host "Giving Keel $NoticeSeconds seconds to notice the app ..."
    Start-Sleep -Seconds $NoticeSeconds
    $new = Set-TestTag $repository $GitHubUser $password $manifest $testTag 2
    Write-Host @"

Moved the tag at $((Get-Date).ToString('HH:mm:ss')), from $($old.Substring(0, 12)) to $($new.Substring(0, 12)).

In Headlamp, stay on Auto-updates (Keel). Within 5 minutes "Last Keel update" should change from
"None yet" to a time. Click the time: To should show $($new.Substring(0, 12)). That is a PASS for Keel.
Workloads > Pods shows whether the cluster could pull the image. A crash there is fine, because the
app has none of its settings; ErrImagePull or ImagePullBackOff is not.
If it does not change, the State column or the messages under Keel say why.

To clean up:
  1. Clusters > Namespaces > the three dots next to $Ns > Delete. That removes the app and the stored token.
  2. Delete the token on GitHub, and the tag $testTag in the package if you like.
"@
}

# Dot-sourced, it only defines the functions.
if ($MyInvocation.InvocationName -ne '.') {
    try { Start-Test } catch { Write-Host "`nkeel-private-test: $($_.Exception.Message)" -ForegroundColor Red; exit 1 }
}
