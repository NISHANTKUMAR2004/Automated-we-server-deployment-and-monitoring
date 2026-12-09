$ErrorActionPreference = "Stop"

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$envValues = @{}
$envFile = Join-Path $repoRoot ".env"

if (Test-Path -LiteralPath $envFile) {
    foreach ($line in Get-Content -LiteralPath $envFile) {
        if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*?)\s*$') {
            $value = $Matches[2].Trim()
            if ($value.Length -ge 2 -and
                (($value[0] -eq '"' -and $value[$value.Length - 1] -eq '"') -or
                ($value[0] -eq "'" -and $value[$value.Length - 1] -eq "'"))) {
                $value = $value.Substring(1, $value.Length - 2)
            }
            $envValues[$Matches[1]] = $value
        }
    }
}

$ec2Host = if ($env:EC2_HOST) { $env:EC2_HOST } elseif ($envValues.EC2_HOST) { $envValues.EC2_HOST } else { "15.135.200.112" }
$ec2User = if ($env:EC2_USER) { $env:EC2_USER } elseif ($envValues.EC2_USER) { $envValues.EC2_USER } else { "ubuntu" }
$sshKeyPath = if ($env:SSH_KEY_PATH) { $env:SSH_KEY_PATH } elseif ($envValues.SSH_KEY_PATH) { $envValues.SSH_KEY_PATH } else { "D:\aws-keys\automated-server-monitoring-key.pem" }

if (-not [System.IO.Path]::IsPathRooted($sshKeyPath)) {
    $sshKeyPath = Join-Path $repoRoot $sshKeyPath
}

if (-not (Test-Path -LiteralPath $sshKeyPath -PathType Leaf)) {
    throw "SSH key not found. Set SSH_KEY_PATH to a valid PEM file in .env."
}

$ssh = Get-Command ssh.exe -ErrorAction SilentlyContinue
if (-not $ssh) {
    throw "OpenSSH client (ssh.exe) was not found. Install the Windows OpenSSH Client."
}

$localPort = 8081
$localUrl = "http://127.0.0.1:$localPort/"
$existingListener = Get-NetTCPConnection -LocalPort $localPort -State Listen -ErrorAction SilentlyContinue
if ($existingListener) {
    try {
        $response = Invoke-WebRequest -UseBasicParsing -Uri $localUrl -TimeoutSec 4
        if ($response.StatusCode -eq 200) {
            Write-Host "Application tunnel is already serving the EC2 site at http://localhost:$localPort."
            exit 0
        }
    } catch {
        throw "Port $localPort is already in use, but it is not serving the EC2 site. Close that listener and retry."
    }
    throw "Port $localPort is already in use, but it is not serving the EC2 site. Close that listener and retry."
}

$stdoutPath = Join-Path $env:TEMP "ams-app-tunnel.stdout.log"
$stderrPath = Join-Path $env:TEMP "ams-app-tunnel.stderr.log"
$arguments = @(
    "-i", $sshKeyPath,
    "-o", "BatchMode=yes",
    "-o", "ExitOnForwardFailure=yes",
    "-o", "ConnectTimeout=10",
    "-o", "ServerAliveInterval=30",
    "-o", "ServerAliveCountMax=3",
    "-o", "StrictHostKeyChecking=accept-new",
    "-N",
    "-L", "127.0.0.1:$localPort`:127.0.0.1:8080",
    "$ec2User@$ec2Host"
)
$quotedArguments = ($arguments | ForEach-Object {
    '"' + ($_ -replace '"', '\"') + '"'
}) -join " "
$tunnel = Start-Process -FilePath $ssh.Source `
    -ArgumentList $quotedArguments `
    -PassThru `
    -WindowStyle Hidden `
    -RedirectStandardOutput $stdoutPath `
    -RedirectStandardError $stderrPath

$deadline = (Get-Date).AddSeconds(20)
$lastError = ""
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 500
    if ($tunnel.HasExited) {
        if (Test-Path -LiteralPath $stderrPath) {
            $lastError = (Get-Content -LiteralPath $stderrPath -Raw).Trim()
        }
        break
    }

    try {
        $response = Invoke-WebRequest -UseBasicParsing -Uri $localUrl -TimeoutSec 3
        if ($response.StatusCode -eq 200) {
            Write-Host "Application tunnel is ready: http://localhost:$localPort"
            exit 0
        }
    } catch {
        $lastError = $_.Exception.Message
    }
}

if (-not $tunnel.HasExited) {
    Stop-Process -Id $tunnel.Id -Force
    $lastError = "Timed out waiting for the EC2 Nginx site on port 8080."
}
if ((Test-Path -LiteralPath $stderrPath) -and -not $lastError) {
    $lastError = (Get-Content -LiteralPath $stderrPath -Raw).Trim()
}
if (-not $lastError) {
    $lastError = "SSH tunnel exited before the EC2 site became reachable."
}
throw "Could not start the application tunnel: $lastError"
