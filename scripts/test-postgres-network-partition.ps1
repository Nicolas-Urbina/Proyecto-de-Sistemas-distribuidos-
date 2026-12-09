param(
  [ValidateRange(30, 120)]
  [int]$DurationSeconds = 30,
  [string]$GatewayUrl = 'http://localhost:8080',
  [switch]$ConfirmPrimaryNetworkPartition
)

$ErrorActionPreference = 'Stop'
if (-not $ConfirmPrimaryNetworkPartition) {
  throw 'This test isolates the PostgreSQL primary from etcd. Review the runbook, then pass -ConfirmPrimaryNetworkPartition to proceed.'
}

$repositoryRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$resultsDirectory = Join-Path $repositoryRoot 'test-results'
New-Item -ItemType Directory -Force -Path $resultsDirectory | Out-Null
$transcriptPath = Join-Path $resultsDirectory "postgres-network-partition-$([guid]::NewGuid().ToString('N')).log"
Start-Transcript -Path $transcriptPath -Force | Out-Null
$leaderContainerId = $null
$dcsNetwork = $null
$partitionActive = $false
$observer = $null
$newLeader = $null
$leaderElectedAt = $null
$failureStartedAt = $null
$proxyRecoveredAt = $null
$applicationRecoveredAt = $null
$rejoined = $false
$reconnectError = $null

function Invoke-Docker {
  param([string[]]$DockerArguments)

  $previousErrorPreference = $ErrorActionPreference
  try {
    $ErrorActionPreference = 'Continue'
    $output = & docker @DockerArguments 2>&1
    $exitCode = $LASTEXITCODE
  } finally {
    $ErrorActionPreference = $previousErrorPreference
  }
  if ($exitCode -ne 0) {
    throw "docker $($DockerArguments -join ' ') failed: $($output -join "`n")"
  }
  return ($output | ForEach-Object { "$_" }) -join "`n"
}

function Get-ClusterMembers {
  param([Parameter(Mandatory = $true)][string]$Service)

  $output = Invoke-Docker -DockerArguments @(
    'compose', 'exec', '-T', $Service,
    'patronictl', '-c', '/etc/patroni.yml', 'list', '--format=json'
  )
  return @(ConvertFrom-Json -InputObject $output)
}

function Test-ContainerConnectedToNetwork {
  param(
    [Parameter(Mandatory = $true)][string]$ContainerId,
    [Parameter(Mandatory = $true)][string]$Network
  )

  $networks = Invoke-Docker -DockerArguments @(
    'inspect', '--format', '{{range $name, $network := .NetworkSettings.Networks}}{{println $name}}{{end}}',
    $ContainerId
  )
  return @($networks -split '\r?\n' | Where-Object { $_ -eq $Network }).Count -gt 0
}

function Test-ProxyWritesToPrimary {
  param(
    [Parameter(Mandatory = $true)][string]$Proxy,
    [Parameter(Mandatory = $true)][string]$Observer
  )

  $command = 'PGPASSWORD="$PATRONI_SUPERUSER_PASSWORD" psql --host="$FAILOVER_PROXY" --username="$PATRONI_SUPERUSER_USERNAME" --dbname=postgres --no-psqlrc --set=ON_ERROR_STOP=1 --tuples-only --no-align --command="BEGIN; CREATE TEMP TABLE failover_probe(id integer); ROLLBACK; SELECT pg_is_in_recovery();"'
  $previousErrorPreference = $ErrorActionPreference
  try {
    $ErrorActionPreference = 'Continue'
    $output = $command | & docker compose exec -T -i -e "FAILOVER_PROXY=$Proxy" $Observer sh 2>&1
    $exitCode = $LASTEXITCODE
  } finally {
    $ErrorActionPreference = $previousErrorPreference
  }
  if ($exitCode -ne 0) {
    Write-Verbose "$Proxy is not routing to a writable primary yet: $($output -join "`n")"
    return $false
  }
  return $output -match '(?m)^\s*f\s*$'
}

function Test-ClusterRecovered {
  param([Parameter(Mandatory = $true)][string]$Service)

  $members = Get-ClusterMembers -Service $Service
  $leaders = @($members | Where-Object { $_.Role -eq 'Leader' -and $_.State -eq 'running' })
  $replicas = @($members | Where-Object {
    $_.Role -in @('Replica', 'Sync Standby') -and $_.State -eq 'streaming'
  })
  return ($leaders.Count -eq 1 -and $replicas.Count -eq 2)
}

try {
  Write-Output "PostgreSQL network-partition evidence: $transcriptPath"
  Write-Output "This test can pause writes while Patroni expires the leader lease."

  $members = Get-ClusterMembers -Service 'patroni1'
  $leaders = @($members | Where-Object { $_.Role -eq 'Leader' -and $_.State -eq 'running' })
  $replicas = @($members | Where-Object {
    $_.Role -in @('Replica', 'Sync Standby') -and $_.State -eq 'streaming'
  })
  if ($leaders.Count -ne 1 -or $replicas.Count -ne 2) {
    throw 'Expected exactly one running primary and two streaming replicas before the test.'
  }

  $leader = [string]$leaders[0].Member
  $observer = [string]$replicas[0].Member
  $leaderContainerId = (Invoke-Docker -DockerArguments @('compose', 'ps', '-q', $leader)).Trim()
  if (-not $leaderContainerId) {
    throw "Could not resolve the primary container for $leader."
  }
  $networks = Invoke-Docker -DockerArguments @(
    'inspect', '--format', '{{range $name, $network := .NetworkSettings.Networks}}{{println $name}}{{end}}',
    $leaderContainerId
  )
  $dcsNetwork = ($networks -split '\r?\n' | Where-Object { $_ -match 'patroni-dcs-net$' } | Select-Object -First 1)
  if (-not $dcsNetwork) {
    throw "Could not resolve the etcd network for $leader."
  }

  Write-Output "Isolating $leader from $dcsNetwork for at least $DurationSeconds seconds, up to $($DurationSeconds + 60) seconds while recovery is verified."
  $failureStartedAt = [DateTime]::UtcNow
  $partitionActive = $true
  Invoke-Docker -DockerArguments @('network', 'disconnect', $dcsNetwork, $leaderContainerId) | Out-Null
  $minimumPartitionDeadline = $failureStartedAt.AddSeconds($DurationSeconds)
  $recoveryDeadline = $minimumPartitionDeadline.AddSeconds(60)

  while ([DateTime]::UtcNow -lt $recoveryDeadline) {
    try {
      $currentMembers = Get-ClusterMembers -Service $observer
      $currentLeaders = @($currentMembers | Where-Object { $_.Role -eq 'Leader' -and $_.State -eq 'running' })
      if ($currentLeaders.Count -eq 1 -and $currentLeaders[0].Member -ne $leader) {
        if (-not $leaderElectedAt) {
          $newLeader = [string]$currentLeaders[0].Member
          $leaderElectedAt = [DateTime]::UtcNow
          $electionSeconds = [Math]::Round(($leaderElectedAt - $failureStartedAt).TotalSeconds, 3)
          Write-Output "Patroni elected replacement $newLeader in ${electionSeconds}s; waiting for HAProxy routing."
        }

        $bothProxiesReady = $true
        foreach ($proxy in @('haproxy-postgres1', 'haproxy-postgres2')) {
          if (-not (Test-ProxyWritesToPrimary -Proxy $proxy -Observer $observer)) {
            $bothProxiesReady = $false
            break
          }
        }
        if ($bothProxiesReady) {
          $proxyRecoveredAt = [DateTime]::UtcNow
          $recoverySeconds = [Math]::Round(($proxyRecoveredAt - $failureStartedAt).TotalSeconds, 3)
          Write-Output "Patroni promoted $newLeader; both HAProxy write routes recovered in ${recoverySeconds}s."
          break
        }
      }
    } catch {
      Write-Verbose "Waiting for Patroni election and HAProxy recovery: $($_.Exception.Message)"
    }
    Start-Sleep -Seconds 1
  }

  if (-not $leaderElectedAt) {
    throw "Patroni did not elect a replacement primary within $($DurationSeconds + 60) seconds."
  }
  if (-not $proxyRecoveredAt) {
    throw "Patroni elected $newLeader, but both HAProxy write routes were not verified within $($DurationSeconds + 60) seconds."
  }

  while ([DateTime]::UtcNow -lt $minimumPartitionDeadline) {
    Start-Sleep -Seconds 1
  }

  while ([DateTime]::UtcNow -lt $recoveryDeadline) {
    try {
      Invoke-WebRequest -UseBasicParsing -Uri "$GatewayUrl/api/salud" -TimeoutSec 5 | Out-Null
      $applicationRecoveredAt = [DateTime]::UtcNow
      break
    } catch {
      Start-Sleep -Seconds 1
    }
  }
  if (-not $applicationRecoveredAt) {
    throw 'The gateway health endpoint did not recover within 60 seconds after PostgreSQL promotion.'
  }
  $applicationRecoverySeconds = [Math]::Round(($applicationRecoveredAt - $failureStartedAt).TotalSeconds, 3)
  Write-Output "Gateway/PostgreSQL health recovered in ${applicationRecoverySeconds}s."
} finally {
  if ($partitionActive) {
    Write-Output "Reconnecting $leader to $dcsNetwork."
    try {
      if (-not (Test-ContainerConnectedToNetwork -ContainerId $leaderContainerId -Network $dcsNetwork)) {
        Invoke-Docker -DockerArguments @('network', 'connect', $dcsNetwork, $leaderContainerId) | Out-Null
      }
      $partitionActive = $false

      $rejoinDeadline = [DateTime]::UtcNow.AddSeconds(120)
      while ([DateTime]::UtcNow -lt $rejoinDeadline) {
        try {
          if (Test-ClusterRecovered -Service $observer) {
            $rejoined = $true
            break
          }
        } catch {
          Write-Verbose "Waiting for Patroni to recover after reconnecting the former primary."
        }
        Start-Sleep -Seconds 2
      }
      if (-not $rejoined) {
        Write-Warning 'The former primary did not rejoin as a replica within 120 seconds; inspect Patroni logs before further action.'
      } else {
        Write-Output 'Patroni recovered one primary and two streaming replicas after reconnect.'
      }
    } catch {
      $reconnectError = $_.Exception.Message
      Write-Warning "Could not reconnect the former primary automatically: $reconnectError"
    }
  }

  Stop-Transcript | Out-Null
}

if (-not $leaderElectedAt -or -not $proxyRecoveredAt) {
  throw 'Network partition test failed; inspect the transcript and Patroni/HAProxy logs.'
}
if (-not $rejoined) {
  throw 'The cluster did not return to one primary and two streaming replicas.'
}
if ($reconnectError) {
  throw "Network recovery failed: $reconnectError"
}
