<#
.SYNOPSIS
Checks on a real cluster that Keel updates an app from a PRIVATE GHCR image.

.DESCRIPTION
Takes one of your private GHCR images and makes a throwaway tag of it (keel-test-<time>) in the
same package. Your own tags are not touched. Then, in a new namespace keel-test, it runs that tag
as Deployment private-app with a pull secret, lets Keel update it, moves the throwaway tag to a
new digest and waits for Keel to roll it out by its 5-minute poll. Takes about 7 minutes.

Needs kubectl and a classic GitHub token with write:packages (that includes read:packages).
The token is typed at a hidden prompt. It is stored in the cluster only as the test's pull secret.
Works in Windows PowerShell 5.1 and PowerShell 7.
#>
[CmdletBinding()]
param(
    [string]$Kubectl = 'kubectl',       # name or path of your kubectl program
    [string]$Kubeconfig,                # default: KUBECONFIG, else .kube\config in your profile
    [string]$Context,                   # default: the kubeconfig's current one
    [string]$Image,                     # ghcr.io/<owner>/<app>:<tag>, private
    [string]$GitHubUser
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$OutputEncoding = New-Object Text.UTF8Encoding $false
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$RegistryHost = 'ghcr.io'
$RegistryUrl = 'https://ghcr.io'
$Ns = 'keel-test'
$App = 'private-app'
$Accept = 'application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'

function Read-Yes($Question) { "$(Read-Host "$Question [y/N]")".Trim() -match '^(y|yes)$' }

function Wait-Until($Seconds, [scriptblock]$Done) {
    $end = (Get-Date).AddSeconds($Seconds)
    while ($true) {
        if (& $Done) { return $true }
        if ((Get-Date) -ge $end) { return $false }
        Start-Sleep -Seconds 5
    }
}

# Secrets go in through $InputText (stdin), never as arguments.
function Invoke-Kube([string[]]$Arguments, [string]$InputText) {
    $ErrorActionPreference = 'Continue' # 5.1 turns a program's stderr into an exception otherwise
    $all = @('--kubeconfig', $script:Kubeconfig, '--context', $script:Context) + $Arguments
    if ($InputText) {
        # In a UTF-8 console, 5.1 starts stdin with a byte order mark, which kubectl does not accept.
        $console = $null; try { $console = [Console]::InputEncoding; [Console]::InputEncoding = $OutputEncoding } catch { $null = $_ }
        try { $out = $InputText | & $script:KubectlPath $all 2>&1; $code = $LASTEXITCODE }
        finally { if ($console) { try { [Console]::InputEncoding = $console } catch { $null = $_ } } }
    } else { $out = & $script:KubectlPath $all 2>&1; $code = $LASTEXITCODE }
    $err = @($out | Where-Object { $_ -is [Management.Automation.ErrorRecord] } | ForEach-Object { "$_" }) -join "`n"
    if ($code -ne 0) { throw "kubectl $($Arguments[0]) failed: $err" }
    @($out | Where-Object { $_ -isnot [Management.Automation.ErrorRecord] }) -join "`n"
}

# One registry call. Returns status, digest and the exact bytes; an HTTP error is a status, not an exception.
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
function Set-TestTag($Repository, $Headers, $Manifest, $Tag, $Blanks) {
    [byte[]]$bytes = $Manifest.Bytes + (@([byte]10) * $Blanks)
    $r = Invoke-Registry PUT "/v2/$Repository/manifests/$Tag" $Headers $bytes $Manifest.Type
    if ($r.Status -ne 201) { throw "$RegistryHost refused the test tag (HTTP $($r.Status)). Does the token have write:packages, and may this user write to the package?" }
    $sha = [Security.Cryptography.SHA256]::Create()
    'sha256:' + ([BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-').ToLower()
}

function Get-TestYaml($TestImage, $User, $Password) {
    $auth = @{ auths = @{ $RegistryHost = @{ username = $User; password = $Password } } } | ConvertTo-Json -Depth 5 -Compress
    $auth = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($auth))
    # The Role is the one the Keel page in Headlamp makes, so the page can manage this app too.
    @"
apiVersion: v1
kind: Secret
type: kubernetes.io/dockerconfigjson
metadata: { name: ghcr-pull, namespace: $Ns }
data: { .dockerconfigjson: $auth }
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: { name: keel-auto-update, namespace: $Ns, labels: { app.kubernetes.io/managed-by: headlamp-keel } }
rules:
  - { apiGroups: [apps], resources: [deployments], resourceNames: [$App], verbs: [update] }
  - { apiGroups: [""], resources: [secrets], resourceNames: [ghcr-pull], verbs: [get] }
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: { name: keel-auto-update, namespace: $Ns, labels: { app.kubernetes.io/managed-by: headlamp-keel } }
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: Role, name: keel-auto-update }
subjects:
  - { kind: ServiceAccount, name: keel, namespace: keel }
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $App
  namespace: $Ns
  annotations:
    keel.sh/policy: force
    keel.sh/matchTag: "true"
    keel.sh/trigger: poll
    keel.sh/pollSchedule: "@every 5m"
spec:
  replicas: 1
  selector: { matchLabels: { app: $App } }
  template:
    metadata: { labels: { app: $App } }
    spec:
      automountServiceAccountToken: false
      imagePullSecrets: [{ name: ghcr-pull }]
      containers:
        - name: app
          image: $TestImage
          imagePullPolicy: Always
"@
}

# Has a pod of the test pulled this digest? The app itself may crash for lack of its settings; that does not matter here.
function Test-Pulled($Digest) {
    $pods = @((Invoke-Kube 'get', 'pods', '-n', $Ns, '-l', "app=$App", '-o', 'json' | ConvertFrom-Json).items)
    [bool]@($pods | Where-Object { @($_.status.containerStatuses | Where-Object { "$($_.imageID)" -like "*$Digest" }) })
}

function Get-PodProblem {
    $pods = @((Invoke-Kube 'get', 'pods', '-n', $Ns, '-l', "app=$App", '-o', 'json' | ConvertFrom-Json).items)
    @($pods | ForEach-Object { $_.status.containerStatuses } | ForEach-Object { "$($_.state.waiting.reason) $($_.state.waiting.message)".Trim() } | Where-Object { $_ }) -join '; '
}

function Get-KeelLog { Invoke-Kube 'logs', '-n', 'keel', 'deploy/keel', '--since=20m' }

function Start-Test {
    $command = @(Get-Command $Kubectl -CommandType Application -ErrorAction SilentlyContinue)[0]
    if (-not $command) { throw "No program '$Kubectl'. Give yours with -Kubectl C:\path\to\it.exe" }
    $script:KubectlPath = $command.Source
    if (-not $Kubeconfig) { $script:Kubeconfig = "$env:KUBECONFIG" }
    if (-not $script:Kubeconfig) { $script:Kubeconfig = Join-Path (Join-Path $HOME .kube) config }
    if (-not (Test-Path -LiteralPath $script:Kubeconfig -PathType Leaf)) { throw "No kubeconfig at $script:Kubeconfig. Give it with -Kubeconfig" }
    if (-not $Context) { $script:Context = "$(& $script:KubectlPath --kubeconfig $script:Kubeconfig config current-context)".Trim() }
    if (-not $script:Context) { throw 'The kubeconfig has no current context; name one with -Context' }

    $keel = Invoke-Kube 'get', 'deploy', 'keel', '-n', 'keel', '-o', 'json' | ConvertFrom-Json
    if (-not $keel.status.readyReplicas) { throw 'Keel is not running on this cluster' }
    Write-Host "Cluster: $script:Context`nKeel:    $(($keel.spec.template.spec.containers[0].image -split '@')[0])`n"
    if (Invoke-Kube 'get', 'ns', $Ns, '--ignore-not-found', '-o', 'name') { throw "Namespace $Ns is there already. If it is left from an earlier test, delete it: kubectl delete ns $Ns" }

    if (-not $Image) { $Image = "$(Read-Host 'Private image, such as ghcr.io/owner/app:tag')".Trim() }
    if ($Image -cnotmatch "^$([regex]::Escape($RegistryHost))/([a-z0-9._/-]+):([A-Za-z0-9._-]+)$") { throw "'$Image' is not like $RegistryHost/owner/app:tag (lower case, with a tag)" }
    $repository = $Matches[1]; $tag = $Matches[2]
    if (-not (Test-Private $repository)) { throw "$RegistryHost/$repository is public, so it would prove nothing. Pick a private image." }
    if (-not $GitHubUser) { $GitHubUser = "$(Read-Host 'GitHub user name')".Trim() }
    $secure = Read-Host 'Classic GitHub token with write:packages (hidden)' -AsSecureString
    $password = (New-Object Net.NetworkCredential '', $secure).Password.Trim()

    $login = Get-RegistryHeaders $repository 'pull,push' $GitHubUser $password
    if ($login.Status -ne 200) { throw "$RegistryHost refused the login (HTTP $($login.Status))" }
    $manifest = Invoke-Registry GET "/v2/$repository/manifests/$tag" $login.Headers
    if ($manifest.Status -ne 200) { throw "Cannot read ${Image} (HTTP $($manifest.Status))" }
    $testTag = 'keel-test-' + (Get-Date).ToUniversalTime().ToString('yyyyMMddHHmmss')
    $testImage = "$RegistryHost/${repository}:$testTag"

    Write-Host "`nThis makes the throwaway tag $testTag in that package and runs it in namespace $Ns.`nThe app starts without its usual settings."
    if (-not (Read-Yes "Go ahead on ${script:Context}?")) { throw 'Stopped. Nothing was changed.' }

    $old = Set-TestTag $repository $login.Headers $manifest $testTag 1
    $null = Invoke-Kube 'create', 'ns', $Ns
    try {
        $null = Invoke-Kube 'apply', '-f', '-' -InputText (Get-TestYaml $testImage $GitHubUser $password)
        Write-Host "`n1/3 Pulling the private image ..."
        if (-not (Wait-Until 180 { Test-Pulled $old })) { throw "The cluster did not pull the image. $(Get-PodProblem)" }
        Write-Host '    Pulled.'
        Write-Host '2/3 Waiting for Keel to notice the app (up to 3 minutes) ...'
        if (-not (Wait-Until 180 { (Get-KeelLog) -split "`n" | Where-Object { $_ -like '*new watch tag digest job added*' -and $_ -like "*$testTag*" } })) {
            throw "Keel did not start watching the image. Its log says:`n$(@((Get-KeelLog) -split "`n" | Where-Object { $_ -like "*$testTag*" -or $_ -like '*level=error*' } | Select-Object -Last 5) -join "`n")"
        }
        $new = Set-TestTag $repository $login.Headers $manifest $testTag 2
        $start = Get-Date
        Write-Host "3/3 Moved the tag to a new digest. Keel checks every 5 minutes; waiting up to 8 ..."
        $done = Wait-Until 480 {
            $cause = (Invoke-Kube 'get', 'deploy', $App, '-n', $Ns, '-o', 'json' | ConvertFrom-Json).metadata.annotations.'kubernetes.io/change-cause'
            "$cause" -like 'keel automated update*' -and (Test-Pulled $new)
        }
        if (-not $done) { throw "Keel did not roll out the new image. $(Get-PodProblem)`n$(@((Get-KeelLog) -split "`n" | Where-Object { $_ -like "*$testTag*" -or $_ -like '*level=error*' } | Select-Object -Last 5) -join "`n")" }
        Write-Host "`nPASS: Keel rolled out the new private image after $([int]((Get-Date) - $start).TotalSeconds) seconds." -ForegroundColor Green
        Write-Host "Old: $old`nNew: $new"
    } finally {
        if (Read-Yes "`nDelete the test app and its stored token (namespace $Ns) now?") {
            $null = Invoke-Kube 'delete', 'ns', $Ns, '--wait=false'; Write-Host 'Deleted.'
        } else { Write-Host "When you are done: kubectl delete ns $Ns" }
        Write-Host "The tag $testTag stays in the package until you delete it on GitHub. Revoke the token if you made it for this."
    }
}

# Dot-sourced, it only defines the functions.
if ($MyInvocation.InvocationName -ne '.') {
    try { Start-Test } catch { Write-Host "`nkeel-private-test: $($_.Exception.Message)" -ForegroundColor Red; exit 1 }
}
