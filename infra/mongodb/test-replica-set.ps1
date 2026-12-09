param(
  [ValidateRange(1, 50)]
  [int]$Iterations = 12
)

$ErrorActionPreference = 'Stop'
$repositoryRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
Push-Location $repositoryRoot
$resultsDirectory = Join-Path $repositoryRoot 'test-results'
New-Item -ItemType Directory -Force -Path $resultsDirectory | Out-Null
$transcriptPath = Join-Path $resultsDirectory "mongodb-replica-set-$([guid]::NewGuid().ToString('N')).log"
Start-Transcript -Path $transcriptPath -Force | Out-Null

$createdTransactionIds = [System.Collections.Generic.List[string]]::new()
$createdAuditTransactionIds = [System.Collections.Generic.List[string]]::new()
$stoppedPrimary = $null
$stoppedPrimaries = [System.Collections.Generic.List[string]]::new()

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
    [string]$Member,
    [ValidateSet('rs0', 'rs1')][string]$ReplicaSet = 'rs0'
  )

  $arguments = @(
    'compose', '--profile', 'mongo-tools', 'run', '--rm', '--no-deps',
    'mongodb-admin'
  )
  $arguments += @('--replica-set', $ReplicaSet)
  if ($Member) {
    $arguments += @('--member', $Member)
  }
  $arguments += @('--eval', $Expression)
  return Invoke-Docker -DockerArguments $arguments
}

function Invoke-AuditWriteThroughModuleC {
  param([Parameter(Mandatory = $true)][string]$PayloadJson)

  $payloadFileName = "mongodb-failover-audit-$([guid]::NewGuid().ToString('N')).json"
  $hostPayloadFile = Join-Path ([System.IO.Path]::GetTempPath()) $payloadFileName
  $containerPayloadFile = "/tmp/$payloadFileName"
  $containerOutput = Invoke-Docker -DockerArguments @('compose', 'ps', '-q', 'nginx-c')
  $containerId = $containerOutput -split "`r?`n" |
    Where-Object { $_ -match '^[0-9a-f]{12,64}$' } |
    Select-Object -First 1
  if (-not $containerId) {
    throw 'Could not resolve the nginx-c container for the Module C audit request.'
  }

  [System.IO.File]::WriteAllText(
    $hostPayloadFile,
    $PayloadJson,
    [System.Text.UTF8Encoding]::new($false)
  )
  try {
    Invoke-Docker -DockerArguments @('cp', $hostPayloadFile, "$containerId`:$containerPayloadFile") | Out-Null
    $output = Invoke-Docker -DockerArguments @(
      'exec', $containerId, 'wget', '-qO-',
      '--header=Content-Type: application/json',
      "--post-file=$containerPayloadFile",
      'http://127.0.0.1:6001/api/auditoria'
    )
    try {
      return ConvertFrom-Json -InputObject $output
    } catch {
      throw "Module C returned invalid JSON after the replica-set failover: $output"
    }
  } finally {
    try {
      Invoke-Docker -DockerArguments @('exec', $containerId, 'rm', '-f', $containerPayloadFile) | Out-Null
    } catch {
      Write-Warning "Could not remove temporary audit payload from nginx-c: $($_.Exception.Message)"
    }
    Remove-Item -LiteralPath $hostPayloadFile -Force
  }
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
  param(
    [string[]]$TransactionIds = @(),
    [string[]]$AuditOnlyTransactionIds = @()
  )

  $transactionIdsToRemove = @($TransactionIds | Select-Object -Unique)
  $auditIds = @(($transactionIdsToRemove + $AuditOnlyTransactionIds) | Select-Object -Unique)
  if ($auditIds.Count -eq 0) {
    return
  }
  if (@($auditIds | Where-Object { $_ -notmatch '^[0-9a-fA-F-]{36}$' }).Count -gt 0) {
    throw 'Refusing to clean test data because a transaction ID is invalid.'
  }

  $idsJavaScript = @($auditIds | ForEach-Object { "'$_'" }) -join ','
  $mongoExpression = "const ids = [$idsJavaScript]; const result = db.getSiblingDB('auditoria_db').historial_transacciones.deleteMany({transaccion_id: { `$in: ids }}); print(result.deletedCount)"
  $mongoDeleted = 0
  foreach ($replicaSet in @('rs0', 'rs1')) {
    $mongoOutput = Invoke-MongoAdmin -ReplicaSet $replicaSet -Expression $mongoExpression
    $mongoMatch = [regex]::Match($mongoOutput, '(?m)^\s*(\d+)\s*$')
    if (-not $mongoMatch.Success) {
      throw "Could not confirm Mongo test-data cleanup on $replicaSet`: $mongoOutput"
    }
    $mongoDeleted += [int]$mongoMatch.Groups[1].Value
  }

  $postgresDeleted = 0
  if ($transactionIdsToRemove.Count -gt 0) {
    $quotedIds = @($transactionIdsToRemove | ForEach-Object { "'$_'" }) -join ','
    $sql = "WITH deleted AS (DELETE FROM transacciones WHERE transaccion_id IN ($quotedIds) RETURNING 1) SELECT count(*) FROM deleted;"
    $postgresCommand = 'PGPASSWORD="$PATRONI_SUPERUSER_PASSWORD" psql --host=haproxy-postgres1 --username="$PATRONI_SUPERUSER_USERNAME" --dbname="$DB_NAME" --no-psqlrc --set=ON_ERROR_STOP=1 --no-align --tuples-only --command="$TEST_SQL"'
    $previousErrorPreference = $ErrorActionPreference
    try {
      $ErrorActionPreference = 'Continue'
      $postgresOutput = $postgresCommand | & docker compose exec -T -i -e "TEST_SQL=$sql" patroni1 sh 2>&1
      $postgresExitCode = $LASTEXITCODE
    } finally {
      $ErrorActionPreference = $previousErrorPreference
    }
    $postgresOutputText = ($postgresOutput | ForEach-Object { "$_" }) -join "`n"
    if ($postgresExitCode -ne 0) {
      throw "Could not delete test transactions from PostgreSQL: $postgresOutputText"
    }
    $postgresMatch = [regex]::Match($postgresOutputText, '(?m)^\s*(\d+)\s*$')
    if (-not $postgresMatch.Success) {
      throw "Could not confirm PostgreSQL test-data cleanup: $postgresOutputText"
    }
    $postgresDeleted = [int]$postgresMatch.Groups[1].Value
  }
  Write-Output "Removed $mongoDeleted test audits from the logical shards and $postgresDeleted PostgreSQL test transactions."
}

function Get-MongoMembers {
  param([ValidateSet('rs0', 'rs1')][string]$ReplicaSet = 'rs0')

  $expression = "print(JSON.stringify(rs.status().members.map((member) => ({name: member.name, state: member.stateStr}))))"
  $output = Invoke-MongoAdmin -ReplicaSet $ReplicaSet -Expression $expression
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
  param([ValidateSet('rs0', 'rs1')][string]$ReplicaSet = 'rs0')

  $members = @(Get-MongoMembers -ReplicaSet $ReplicaSet)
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

function Get-PartitionIndex {
  param([Parameter(Mandatory = $true)][string]$TransactionId)

  [uint64]$hash = 2166136261
  foreach ($byte in [System.Text.Encoding]::UTF8.GetBytes($TransactionId)) {
    $hash = ([uint64]($hash -bxor [uint64]$byte) * [uint64]16777619) -band [uint64]4294967295
  }
  return [int]($hash % 2)
}

function New-TestTransactionIdForPartition {
  param([Parameter(Mandatory = $true)][ValidateSet(0, 1)][int]$Partition)

  do {
    $transactionId = [guid]::NewGuid().ToString()
  } while ((Get-PartitionIndex -TransactionId $transactionId) -ne $Partition)
  return $transactionId
}

try {
  Write-Output "MongoDB replica-set test evidence: $transcriptPath"
  $replicaSetMembers = @{
    rs0 = @('mongodb1', 'mongodb2', 'mongodb3')
    rs1 = @('mongodb4', 'mongodb5', 'mongodb6')
  }
  foreach ($replicaSet in @('rs0', 'rs1')) {
    $members = @(Get-MongoMembers -ReplicaSet $replicaSet)
    if (
      $members.Count -ne 3 -or
      @($members | Where-Object { $_.state -eq 'PRIMARY' }).Count -ne 1 -or
      @($members | Where-Object { $_.state -eq 'SECONDARY' }).Count -ne 2
    ) {
      throw "$replicaSet is not healthy: $($members | ConvertTo-Json -Compress)"
    }
    $memberSummary = @($members | ForEach-Object { "$($_.name)=$($_.state)" }) -join ', '
    Write-Output "$replicaSet members: $memberSummary"

    $baselineCounts = @{}
    foreach ($member in $replicaSetMembers[$replicaSet]) {
      $baselineCounts[$member] = Get-AuditCount -Member $member
    }
    if (($baselineCounts.Values | Select-Object -Unique).Count -ne 1) {
      throw "$replicaSet audit counts differ across members: $($baselineCounts | ConvertTo-Json -Compress)"
    }
    Write-Output "$replicaSet audit documents on each member: $($baselineCounts[$replicaSetMembers[$replicaSet][0]])"
  }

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

  foreach ($replicaSet in @('rs0', 'rs1')) {
    $partition = if ($replicaSet -eq 'rs0') { 0 } else { 1 }
    $stoppedPrimary = Get-PrimaryName -ReplicaSet $replicaSet
    $failedMember = $stoppedPrimary
    $stoppedPrimaries.Add($stoppedPrimary)
    Write-Output "Stopping $replicaSet primary $stoppedPrimary to verify election and driver recovery."
    Invoke-Docker -DockerArguments @('compose', 'stop', $stoppedPrimary) | Out-Null

    try {
      $electionTimer = [System.Diagnostics.Stopwatch]::StartNew()
      $deadline = [DateTime]::UtcNow.AddSeconds(90)
      $newPrimary = $null
      while ([DateTime]::UtcNow -lt $deadline) {
        try {
          $candidate = Get-PrimaryName -ReplicaSet $replicaSet
          if ($candidate -ne $stoppedPrimary) {
            $newPrimary = $candidate
            break
          }
        } catch {
          Write-Verbose "$replicaSet election is still in progress."
        }
        Start-Sleep -Seconds 2
      }
      $electionTimer.Stop()
      if (-not $newPrimary) {
        throw "$replicaSet did not elect a replacement primary within 90 seconds."
      }
      Write-Output "$replicaSet elected $newPrimary after $([Math]::Round($electionTimer.Elapsed.TotalMilliseconds))ms."

      $auditTransactionId = New-TestTransactionIdForPartition -Partition $partition
      $recoveryPayload = @{
        transaccion_id = $auditTransactionId
        evento = 'REPLICA_SET_FAILOVER_TEST'
        origen_ip = '127.0.0.1'
        payload_hash = "failover-$runId-$replicaSet"
      } | ConvertTo-Json -Compress
      $recoveryResponse = Invoke-AuditWriteThroughModuleC -PayloadJson $recoveryPayload
      if (-not $recoveryResponse.auditoria_id) {
        throw "$replicaSet Module C write after election returned no audit ID."
      }
      $createdAuditTransactionIds.Add($auditTransactionId)
      Write-Output "$replicaSet Module C write after election succeeded."
    } finally {
      Start-ComposeContainer -Service $stoppedPrimary
      $stoppedPrimary = $null
    }

    $rejoinDeadline = [DateTime]::UtcNow.AddSeconds(120)
    $rejoined = $false
    $rejoinedState = $null
    while ([DateTime]::UtcNow -lt $rejoinDeadline) {
      try {
        $members = @(Get-MongoMembers -ReplicaSet $replicaSet)
        $returnedMember = @($members | Where-Object { $_.name -like "$failedMember`:27017" })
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
        Write-Verbose "Waiting for $replicaSet member to rejoin."
      }
      Start-Sleep -Seconds 2
    }
    if (-not $rejoined) {
      throw "$failedMember did not rejoin $replicaSet within 120 seconds."
    }
    Write-Output "$replicaSet member $failedMember rejoined as $rejoinedState."
  }

  $allTestTransactionIds = @($createdTransactionIds.ToArray() + $createdAuditTransactionIds.ToArray())
  foreach ($replicaSet in @('rs0', 'rs1')) {
    $partition = if ($replicaSet -eq 'rs0') { 0 } else { 1 }
    $shardTransactionIds = @($allTestTransactionIds | Where-Object {
      (Get-PartitionIndex -TransactionId $_) -eq $partition
    })
    foreach ($member in $replicaSetMembers[$replicaSet]) {
      $replicatedCount = Get-TestAuditCount -Member $member -TransactionIds $shardTransactionIds
      if ($replicatedCount -ne $shardTransactionIds.Count) {
        throw "$member contains $replicatedCount of $($shardTransactionIds.Count) audits for $replicaSet."
      }
      Write-Output "$member replicated all $replicatedCount test audits for $replicaSet."
    }
    Write-Output "RPO check $replicaSet`: all $($shardTransactionIds.Count) acknowledged audit records survived on every member."
  }

  if ($failedRequests.Count -gt 0) {
    throw "$($failedRequests.Count) concurrent HTTP requests failed."
  }
} finally {
  foreach ($service in $stoppedPrimaries) {
    $serviceState = & docker compose ps --status running -q $service 2>$null
    if ($LASTEXITCODE -eq 0 -and -not $serviceState) {
      Start-ComposeContainer -Service $service
    }
  }

  foreach ($transactionId in $createdTransactionIds) {
    if (-not $transactionId) {
      Write-Warning 'A successful test response did not contain a transaction ID.'
    }
  }
  try {
    Remove-TestTransactions `
      -TransactionIds $createdTransactionIds.ToArray() `
      -AuditOnlyTransactionIds $createdAuditTransactionIds.ToArray()
  } catch {
    Write-Warning "Test-data cleanup failed: $($_.Exception.Message)"
  }
  Stop-Transcript | Out-Null

  Pop-Location
}
