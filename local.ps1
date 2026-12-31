#Requires -Version 7
<#
  Local test environment on Podman. Needs only Podman; everything else runs in containers.

    .\local.ps1 up        create the cluster, build the images, deploy Redis and the demo app
    .\local.ps1 test      run the end-to-end test, including failover (about 5 minutes)
    .\local.ps1 deploy    rebuild the images and deploy again to the running cluster
    .\local.ps1 status    show what is running
    .\local.ps1 undeploy  remove Redis and the app (with all data), keep the cluster
    .\local.ps1 down      delete the whole cluster (add -StopMachine to stop Podman too)

  Uses its own kubeconfig (.local\kubeconfig). Your own kubeconfig is never read or changed.
#>
param(
    [Parameter(Mandatory)][ValidateSet('up', 'test', 'deploy', 'status', 'undeploy', 'down')][string]$Command,
    [switch]$StopMachine
)
$ErrorActionPreference = 'Stop'
$KindVersion = 'v0.33.0'
$KindSha256 = '4b22adaa135368c5a465d56bbd8e520cbea87272a06ca00b6078e7b81515c9fc'
$NodeImage = 'docker.io/kindest/node:v1.34.11@sha256:44e222ee2132dab25ff87301682f89eb82c7880ea3a1bf543bfe9708fd08d67d'
$Cluster = 'redis-lab'
$Toolbox = 'localhost/redis-toolbox:1.0.0'
$AppImages = @{ app = 'localhost/redis-demo-app:1.0.0'; tests = 'localhost/redis-demo-tests:1.0.0' }
$Local = Join-Path $PSScriptRoot '.local'
$Kind = Join-Path $Local 'bin/kind.exe'
$env:KUBECONFIG = Join-Path $Local 'kubeconfig'
$env:KIND_EXPERIMENTAL_PROVIDER = 'podman'

function Step($text) { Write-Host "`n>> $text" -ForegroundColor Cyan }
function Run([scriptblock]$block) {
    & $block
    if ($LASTEXITCODE) { throw "Failed (exit code $LASTEXITCODE): $("$block".Trim())" }
}
function Start-Podman {
    podman info *> $null
    if (-not $LASTEXITCODE) { return }
    Step 'Starting the Podman machine'
    if (-not (podman machine list --format '{{.Name}}')) { Run { podman machine init } }
    podman machine start | Out-Host
    podman info *> $null
    if ($LASTEXITCODE) { throw 'Podman does not answer. Check "podman machine list".' }
}
function Get-Kind {
    if (Test-Path $Kind) { return }
    Step "Downloading kind $KindVersion"
    New-Item -ItemType Directory -Force (Split-Path $Kind) | Out-Null
    $download = "$Kind.download"
    Invoke-WebRequest "https://github.com/kubernetes-sigs/kind/releases/download/$KindVersion/kind-windows-amd64" -OutFile $download
    if ((Get-FileHash $download -Algorithm SHA256).Hash -ne $KindSha256) { throw 'kind: checksum mismatch' }
    Move-Item $download $Kind
}
function Test-Cluster { (& $Kind get clusters 2>$null) -contains $Cluster }
function Assert-Cluster { if (-not (Test-Cluster)) { throw 'No cluster. Run: .\local.ps1 up' }; Start-Nodes }
function Start-Nodes {
    # The nodes stay stopped after a reboot
    $nodes = @(podman ps -aq --filter "label=io.x-k8s.kind.cluster=$Cluster" --filter status=exited)
    if (-not $nodes) { return }
    Step 'Starting the stopped cluster nodes'
    Run { podman start @nodes | Out-Null }
    # "Ready" is remembered from before the stop, so wait for the pods as well
    $kubectl = 'exec', "$Cluster-control-plane", 'kubectl', '--kubeconfig', '/etc/kubernetes/admin.conf'
    foreach ($i in 1..60) {
        Start-Sleep 5
        podman @kubectl wait --for=condition=Ready nodes --all --timeout=5s *> $null
        if ($LASTEXITCODE) { continue }
        podman @kubectl -n kube-system rollout status daemonset/kindnet --timeout=5s *> $null
        if (-not $LASTEXITCODE) { return }
    }
    throw 'The cluster did not come back. Run: .\local.ps1 down, then up'
}
function Build-Images {
    Step 'Building the images (unit tests run here)'
    Run { podman build -q -t $Toolbox "$PSScriptRoot/toolbox" }
    foreach ($target in $AppImages.Keys) { Run { podman build -q --target $target -t $AppImages[$target] "$PSScriptRoot/app" } }
}
function Import-Images {
    Step 'Loading the app images into the cluster'
    $archive = Join-Path $Local 'images.tar'
    Remove-Item $archive -ErrorAction Ignore
    Run { podman save -q --multi-image-archive -o $archive $AppImages.Values }
    Run { & $Kind load image-archive $archive --name $Cluster }
    Remove-Item $archive
}
function Invoke-Toolbox {
    # The toolbox joins the cluster's own network, so it uses the internal API address
    $inside = & $Kind get kubeconfig --internal --name $Cluster 2>$null
    Set-Content (Join-Path $Local 'kubeconfig-internal') $inside
    $command = $args
    Run { podman run --rm --network kind -v "${PSScriptRoot}:/work" -e KUBECONFIG=/work/.local/kubeconfig-internal `
            -e ANSIBLE_CONFIG=/work/ansible/ansible.cfg -e PYTHONWARNINGS=ignore $Toolbox @command }
}
function Invoke-Playbook($name) {
    Invoke-Toolbox ansible-playbook -i ansible/inventories/local.yml "ansible/$name.yml" @args
}

New-Item -ItemType Directory -Force $Local | Out-Null
Start-Podman
Get-Kind

switch ($Command) {
    'up' {
        Build-Images
        if (Test-Cluster) { Start-Nodes }
        else {
            Step 'Creating the cluster'
            Run { & $Kind create cluster --config "$PSScriptRoot/local/kind-config.yaml" --image $NodeImage --wait 120s }
        }
        Import-Images
        Step 'Deploying'
        Invoke-Playbook deploy
        Write-Host "`nReady: http://localhost:18080" -ForegroundColor Green
    }
    'deploy' {
        Assert-Cluster
        Build-Images
        Import-Images
        Step 'Deploying'
        Invoke-Playbook deploy
        # The image tag does not change, so restart to pick up a new build
        Invoke-Toolbox kubectl -n redis-demo rollout restart deployment/redis-demo-app
        Invoke-Toolbox kubectl -n redis-demo rollout status deployment/redis-demo-app --timeout=300s
    }
    'test' { Assert-Cluster; Step 'Testing'; Invoke-Playbook test }
    'status' { Assert-Cluster; Invoke-Toolbox kubectl get nodes; Invoke-Toolbox kubectl get 'pods,svc,pvc' -A -l '!tier,!k8s-app' -o wide }
    'undeploy' { Assert-Cluster; Step 'Removing Redis and the app'; Invoke-Playbook destroy -e confirm_destroy=yes }
    'down' {
        Step 'Deleting the cluster'
        Run { & $Kind delete cluster --name $Cluster }
        Remove-Item (Join-Path $Local 'kubeconfig*') -ErrorAction Ignore
        if ($StopMachine) { Run { podman machine stop } }
        Write-Host "`nGone. Images stay cached, so the next 'up' is quick." -ForegroundColor Green
    }
}
