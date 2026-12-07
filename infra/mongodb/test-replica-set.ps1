param(
  [ValidateRange(1, 50)]
  [int]$Iterations = 12
)

$ErrorActionPreference = 'Stop'
$repositoryRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
Push-Location $repositoryRoot

$createdTransactionIds = [System.Collections.Generic.List[string]]::new()
$stoppedPrimary = $null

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

function Invoke-MongoAdmin {
  param(
    [Parameter(Mandatory = $true)][string]$Expression,
    [string]$Member
  )

  $arguments = @(
    'compose', '--profile', 'mongo-tools', 'run', '--rm', '--no-deps',
    'mongodb-admin'
  )
  if ($Member) {
    $arguments += @('--member', $Member)
  }
  $arguments += @('--eval', $Expression)
  return Invoke-Docker -DockerArguments $arguments
}

function Start-ComposeContainer {
  param([Parameter(Mandatory = $true)][string]$Service)

  $output = Invoke-Docker -DockerArguments @('compose', 'ps', '--all', '-q', $Service)
  $containerId = ($output -split '\r?\n' | Where-Object { $_ -match '^[a-f0-9]{12,64}$' } | Select-Object -First 1)
  if (-not $containerId) {
    throw "Could not resolve the container for Compose service $Service."
  }
  Invoke-Docker -DockerArguments @('start', $containerId) | Out-Null
}

function Remove-TestTransactions {
  param([Parameter(Mandatory = $true)][string[]]$TransactionIds)

  $ids = @($TransactionIds | Select-Object -Unique)
  if ($ids.Count -eq 0) {
    return
  }
  if (@($ids | Where-Object { $_ -notmatch '^[0-9a-fA-F-]{36}$' }).Count -gt 0) {
    throw 'Refusing to clean test data because a transaction ID is invalid.'
  }

  $idsJavaScript = @($ids | ForEach-Object { "'$_'" }) -join ','
  $mongoExpression = "const ids = [$idsJavaScript]; const result = db.getSiblingDB('auditoria_db').historial_transacciones.deleteMany({transaccion_id: { `$in: ids }}); print(result.deletedCount)"
  $mongoOutput = Invoke-MongoAdmin -Expression $mongoExpression
  $mongoMatch = [regex]::Match($mongoOutput, '(?m)^\s*(\d+)\s*$')
  if (-not $mongoMatch.Success) {
    throw "Could not confirm Mongo test-data cleanup: $mongoOutput"
  }

  $moduleBContainer = (Invoke-Docker -DockerArguments @('compose', 'ps', '-q', 'modulo-b1') -split '\r?\n' | Where-Object { $_ -match '^[a-f0-9]{12,64}$' } | Select-Object -First 1)
  if (-not $moduleBContainer) {
    throw 'Could not resolve a running module B container for safe test-data cleanup.'
  }
  $moduleEnvironment = Invoke-Docker -DockerArguments @('inspect', '--format', '{{range .Config.Env}}{{println .}}{{end}}', $moduleBContainer)
  $databaseUrlLine = ($moduleEnvironment -split '\r?\n' | Where-Object { $_ -like 'DATABASE_URL=*' } | Select-Object -First 1)
  if (-not $databaseUrlLine) {
    throw 'Could not resolve module B database configuration for test-data cleanup.'
  }
  $databaseUri = [uri]$databaseUrlLine.Substring('DATABASE_URL='.Length)
  $databaseUser = [uri]::UnescapeDataString($databaseUri.UserInfo.Split(':')[0])
  $databaseName = [uri]::UnescapeDataString($databaseUri.AbsolutePath.TrimStart('/'))
  $postgresContainer = (Invoke-Docker -DockerArguments @('compose', 'ps', '--all', '-q', 'db-relacional') -split '\r?\n' | Where-Object { $_ -match '^[a-f0-9]{12,64}$' } | Select-Object -First 1)
  if (-not $postgresContainer) {
    throw 'Could not resolve the existing PostgreSQL container for safe test-data cleanup.'
  }

  $quotedIds = @($ids | ForEach-Object { "'$_'" }) -join ','
  $sql = "WITH deleted AS (DELETE FROM transacciones WHERE transaccion_id IN ($quotedIds) RETURNING 1) SELECT count(*) FROM deleted;"
  $postgresOutput = Invoke-Docker -DockerArguments @('exec', $postgresContainer, 'psql', '-U', $databaseUser, '-d', $databaseName, '-v', 'ON_ERROR_STOP=1', '-Atc', $sql)
  $postgresMatch = [regex]::Match($postgresOutput, '(?m)^\s*(\d+)\s*$')
  if (-not $postgresMatch.Success) {
    throw "Could not confirm PostgreSQL test-data cleanup: $postgresOutput"
  }
  Write-Output "Removed $($mongoMatch.Groups[1].Value) test audits and $($postgresMatch.Groups[1].Value) test transactions."
}

function Get-MongoMembers {
  $expression = "print(JSON.stringify(rs.status().members.map((member) => ({name: member.name, state: member.stateStr}))))"
  $output = Invoke-MongoAdmin -Expression $expression
  $jsonLine = ($output -split "`r?`n" | Where-Object { $_ -match '^\s*\[\{"name":' } | Select-Object -Last 1)
  if (-not $jsonLine) {
    throw "MongoDB status response did not contain member data: $output"
  }
  $members = ConvertFrom-Json -InputObject $jsonLine
  foreach ($member in $members) {
    $member
  }
}

function Get-PrimaryName {
  $members = @(Get-MongoMembers)
  $primary = @($members | Where-Object { $_.state -eq 'PRIMARY' })
  if ($primary.Count -ne 1) {
    throw "Expected one MongoDB primary; found $($primary.Count)."
  }
  return ($primary[0].name -split ':')[0]
}

function Get-AuditCount {
  param([Parameter(Mandatory = $true)][string]$Member)

  $expression = "print(db.getSiblingDB('auditoria_db').historial_transacciones.countDocuments({}))"
  $output = Invoke-MongoAdmin -Member $Member -Expression $expression
  $match = [regex]::Match($output, '(?m)^\s*(\d+)\s*$')
  if (-not $match.Success) {
    throw "Could not read the audit count from $Member`: $output"
  }
  return [int]$match.Groups[1].Value
}

function Get-TestAuditCount {
  param(
    [Parameter(Mandatory = $true)][string]$Member,
    [Parameter(Mandatory = $true)][string[]]$TransactionIds
  )

  $ids = @($TransactionIds)
  if (@($ids | Where-Object { $_ -notmatch '^[0-9a-fA-F-]{36}$' }).Count -gt 0) {
    throw 'Refusing to query audit records because a transaction ID is invalid.'
  }
  $idsJavaScript = @($ids | ForEach-Object { "'$_'" }) -join ','
  $expression = "const ids = [$idsJavaScript]; const collection = db.getSiblingDB('auditoria_db').historial_transacciones; print(ids.reduce((total, id) => total + collection.countDocuments({transaccion_id: id}), 0))"
  $output = Invoke-MongoAdmin -Member $Member -Expression $expression
  $match = [regex]::Match($output, '(?m)^\s*(\d+)\s*$')
  if (-not $match.Success) {
    throw "Could not verify audit replication on $Member`: $output"
  }
  return [int]$match.Groups[1].Value
}

try {
  $members = @(Get-MongoMembers)
  if (
    $members.Count -ne 3 -or
    @($members | Where-Object { $_.state -eq 'PRIMARY' }).Count -ne 1 -or
    @($members | Where-Object { $_.state -eq 'SECONDARY' }).Count -ne 2
  ) {
    throw "Replica set is not healthy: $($members | ConvertTo-Json -Compress)"
  }
  $memberSummary = @($members | ForEach-Object { "$($_.name)=$($_.state)" }) -join ', '
  Write-Output "Replica set members: $memberSummary"

  $baselineCounts = @{}
  foreach ($member in @('mongodb1', 'mongodb2', 'mongodb3')) {
    $baselineCounts[$member] = Get-AuditCount -Member $member
  }
  if (($baselineCounts.Values | Select-Object -Unique).Count -ne 1) {
    throw "Existing audit counts differ across members: $($baselineCounts | ConvertTo-Json -Compress)"
  }
  Write-Output "Existing audit documents on each member: $($baselineCounts['mongodb1'])"

  $jobs = @()
  $batchTimer = [System.Diagnostics.Stopwatch]::StartNew()
  $runId = [guid]::NewGuid().ToString('N')
  foreach ($index in 1..$Iterations) {
    $payload = @{
      monto = 1
      moneda = 'HA'
      cuenta_origen = "rs-test-$runId-$index"
      cuenta_destino = "rs-target-$runId-$index"
      descripcion = "Mongo replica-set resilience test $runId"
    } | ConvertTo-Json -Compress

    $jobs += Start-Job -ArgumentList $payload -ScriptBlock {
      param($requestBody)
      $timer = [System.Diagnostics.Stopwatch]::StartNew()
      try {
        $response = Invoke-RestMethod `
          -Uri 'http://localhost:8080/api/transacciones' `
          -Method Post `
          -ContentType 'application/json' `
          -Body $requestBody `
          -TimeoutSec 60
        $timer.Stop()
        [pscustomobject]@{
          Success = $true
          TransactionId = [string]$response.transaccion.transaccion_id
          LatencyMs = [Math]::Round($timer.Elapsed.TotalMilliseconds, 2)
          Error = ''
        }
      } catch {
        $timer.Stop()
        [pscustomobject]@{
          Success = $false
          TransactionId = ''
          LatencyMs = [Math]::Round($timer.Elapsed.TotalMilliseconds, 2)
          Error = $_.Exception.Message
        }
      }
    }
  }

  Wait-Job -Job $jobs | Out-Null
  $results = @()
  foreach ($job in $jobs) {
    $results += Receive-Job -Job $job
  }
  Remove-Job -Job $jobs -Force
  $batchTimer.Stop()

  $successfulRequests = @($results | Where-Object { $_.Success })
  foreach ($result in $successfulRequests) {
    if ($result.TransactionId) {
      $createdTransactionIds.Add($result.TransactionId)
    }
  }
  $failedRequests = @($results | Where-Object { -not $_.Success })
  if ($failedRequests.Count -gt 0) {
    Write-Output "Concurrent requests failed: $($failedRequests.Count)"
    $failedRequests | ForEach-Object { Write-Output "  $($_.Error)" }
  }

  $latencies = @($successfulRequests | ForEach-Object { [double]$_.LatencyMs } | Sort-Object)
  if ($latencies.Count -gt 0) {
    $p95 = $latencies[[Math]::Max(0, [Math]::Ceiling($latencies.Count * 0.95) - 1)]
    $p99 = $latencies[[Math]::Max(0, [Math]::Ceiling($latencies.Count * 0.99) - 1)]
    $tps = [Math]::Round($successfulRequests.Count / $batchTimer.Elapsed.TotalSeconds, 2)
    Write-Output "Concurrent load: $($successfulRequests.Count)/$Iterations successful; TPS=$tps; p95=${p95}ms; p99=${p99}ms"
  }

  $stoppedPrimary = Get-PrimaryName
  Write-Output "Stopping current primary $stoppedPrimary to verify election and driver recovery."
  Invoke-Docker -DockerArguments @('compose', 'stop', $stoppedPrimary) | Out-Null

  try {
    $electionTimer = [System.Diagnostics.Stopwatch]::StartNew()
    $deadline = [DateTime]::UtcNow.AddSeconds(90)
    $newPrimary = $null
    while ([DateTime]::UtcNow -lt $deadline) {
      try {
        $candidate = Get-PrimaryName
        if ($candidate -ne $stoppedPrimary) {
          $newPrimary = $candidate
          break
        }
      } catch {
        Write-Verbose "Replica-set election is still in progress."
      }
      Start-Sleep -Seconds 2
    }
    $electionTimer.Stop()
    if (-not $newPrimary) {
      throw "No replacement primary was elected within 90 seconds."
    }
    Write-Output "Elected $newPrimary after $([Math]::Round($electionTimer.Elapsed.TotalMilliseconds))ms."

    $recoveryPayload = @{
      monto = 1
      moneda = 'HA'
      cuenta_origen = "rs-recovery-$runId"
      cuenta_destino = "rs-recovery-target-$runId"
      descripcion = "Mongo primary failover recovery test $runId"
    } | ConvertTo-Json -Compress
    $recoveryResponse = Invoke-RestMethod `
      -Uri 'http://localhost:8080/api/transacciones' `
      -Method Post `
      -ContentType 'application/json' `
      -Body $recoveryPayload `
      -TimeoutSec 60
    $recoveryTransactionId = [string]$recoveryResponse.transaccion.transaccion_id
    if (-not $recoveryTransactionId) {
      throw 'The application did not return a transaction ID after primary failover.'
    }
    $createdTransactionIds.Add($recoveryTransactionId)
    Write-Output "Application write after election succeeded: $recoveryTransactionId"
  } finally {
    Start-ComposeContainer -Service $stoppedPrimary
  }

  $rejoinDeadline = [DateTime]::UtcNow.AddSeconds(120)
  $rejoined = $false
  $rejoinedState = $null
  while ([DateTime]::UtcNow -lt $rejoinDeadline) {
    try {
      $members = @(Get-MongoMembers)
      $returnedMember = @($members | Where-Object { $_.name -like "$stoppedPrimary`:27017" })
      $primaryCount = @($members | Where-Object { $_.state -eq 'PRIMARY' }).Count
      $secondaryCount = @($members | Where-Object { $_.state -eq 'SECONDARY' }).Count
      if (
        $returnedMember.Count -eq 1 -and
        $returnedMember[0].state -in @('PRIMARY', 'SECONDARY') -and
        $members.Count -eq 3 -and
        $primaryCount -eq 1 -and
        $secondaryCount -eq 2
      ) {
        $rejoined = $true
        $rejoinedState = $returnedMember[0].state
        break
      }
    } catch {
      Write-Verbose "Waiting for the restarted member to rejoin."
    }
    Start-Sleep -Seconds 2
  }
  if (-not $rejoined) {
    throw "$stoppedPrimary did not rejoin as SECONDARY within 120 seconds."
  }
  Write-Output "$stoppedPrimary rejoined as $rejoinedState."

  $expectedTestAudits = $createdTransactionIds.Count
  foreach ($member in @('mongodb1', 'mongodb2', 'mongodb3')) {
    $replicatedCount = Get-TestAuditCount -Member $member -TransactionIds $createdTransactionIds.ToArray()
    if ($replicatedCount -ne $expectedTestAudits) {
      throw "$member contains $replicatedCount of $expectedTestAudits test audits."
    }
    Write-Output "$member replicated all $replicatedCount test audits."
  }

  if ($failedRequests.Count -gt 0) {
    throw "$($failedRequests.Count) concurrent HTTP requests failed."
  }
} finally {
  if ($stoppedPrimary) {
    $serviceState = & docker compose ps --status running -q $stoppedPrimary 2>$null
    if ($LASTEXITCODE -eq 0 -and -not $serviceState) {
      Start-ComposeContainer -Service $stoppedPrimary
    }
  }

  foreach ($transactionId in $createdTransactionIds) {
    if (-not $transactionId) {
      Write-Warning 'A successful test response did not contain a transaction ID.'
    }
  }
  try {
    Remove-TestTransactions -TransactionIds $createdTransactionIds.ToArray()
  } catch {
    Write-Warning "Test-data cleanup failed: $($_.Exception.Message)"
  }

  Pop-Location
}
