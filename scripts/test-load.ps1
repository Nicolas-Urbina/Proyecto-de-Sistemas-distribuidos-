param(
  [ValidateRange(1, 25)]
  [int]$Users = 3,
  [ValidateRange(1, 50)]
  [int]$RequestsPerUser = 10,
  [string]$GatewayUrl = 'http://localhost:8080'
)

$ErrorActionPreference = 'Stop'
$repositoryRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$resultsDirectory = Join-Path $repositoryRoot 'test-results'
New-Item -ItemType Directory -Force -Path $resultsDirectory | Out-Null
$runId = [guid]::NewGuid().ToString('N')
$transcriptPath = Join-Path $resultsDirectory "load-test-$runId.log"
$summaryPath = Join-Path $resultsDirectory "load-test-$runId.csv"
$createdTransactionIds = [System.Collections.Generic.List[string]]::new()
$allResults = [System.Collections.Generic.List[object]]::new()

function Get-PostgresConnectionCount {
  $command = 'PGPASSWORD="$PATRONI_SUPERUSER_PASSWORD" psql --host=haproxy-postgres1 --username="$PATRONI_SUPERUSER_USERNAME" --dbname="$DB_NAME" --no-psqlrc --tuples-only --no-align --command="SELECT count(*) FROM pg_stat_activity WHERE datname = current_database();"'
  $output = $command | & docker compose exec -T -i patroni1 sh 2>&1
  if ($LASTEXITCODE -ne 0) {
    throw "Could not read PostgreSQL connection count: $($output -join "`n")"
  }
  $match = [regex]::Match(($output -join "`n"), '(?m)^\s*(\d+)\s*$')
  if (-not $match.Success) {
    throw "PostgreSQL connection count was not returned: $($output -join "`n")"
  }
  return [int]$match.Groups[1].Value
}

function Write-ResourceSnapshot {
  param([Parameter(Mandatory = $true)][string]$Label)

  Write-Host "Resource snapshot ($Label):"
  $stats = & docker stats --no-stream --format '{{.Name}},{{.CPUPerc}},{{.MemUsage}}' 2>&1
  if ($LASTEXITCODE -ne 0) {
    throw "docker stats failed: $($stats -join "`n")"
  }
  $stats | ForEach-Object { Write-Host "  $_" }
  Write-Host "  PostgreSQL active connections: $(Get-PostgresConnectionCount)"
}

function Invoke-LoadStage {
  param(
    [Parameter(Mandatory = $true)][string]$Name,
    [Parameter(Mandatory = $true)][int]$ConcurrentUsers
  )

  Write-Host "`nStarting $Name with $ConcurrentUsers concurrent users."
  Write-ResourceSnapshot -Label "$Name before"
  $jobs = @()
  $timer = [System.Diagnostics.Stopwatch]::StartNew()
  try {
    for ($worker = 1; $worker -le $ConcurrentUsers; $worker++) {
      $jobs += Start-Job -ArgumentList $GatewayUrl, $runId, $Name, $worker, $RequestsPerUser -ScriptBlock {
        param($BaseUrl, $TestRunId, $StageName, $WorkerId, $RequestCount)

        for ($index = 1; $index -le $RequestCount; $index++) {
          $isRead = ($index % 5 -eq 0)
          $requestUri = if ($isRead) { "$BaseUrl/api/pedidos" } else { "$BaseUrl/api/transacciones" }
          $requestTimer = [System.Diagnostics.Stopwatch]::StartNew()
          $transactionId = ''
          $errorMessage = ''
          try {
            if ($isRead) {
              Invoke-RestMethod -Uri $requestUri -Method Get -TimeoutSec 60 | Out-Null
            } else {
              $payload = @{
                monto = 1
                moneda = 'LOAD'
                cuenta_origen = "load-$TestRunId-$StageName-$WorkerId-$index"
                cuenta_destino = "carga-controlada"
                descripcion = "Prueba de carga $TestRunId"
              } | ConvertTo-Json -Compress
              $response = Invoke-RestMethod -Uri $requestUri -Method Post `
                -ContentType 'application/json' -Body $payload -TimeoutSec 60
              $transactionId = [string]$response.transaccion.transaccion_id
              if (-not $transactionId) {
                throw 'Successful POST did not return a transaction ID.'
              }
            }
          } catch {
            $errorMessage = $_.Exception.Message
          } finally {
            $requestTimer.Stop()
          }

          [pscustomobject]@{
            Stage = $StageName
            Worker = $WorkerId
            Kind = if ($isRead) { 'GET' } else { 'POST' }
            Success = [string]::IsNullOrEmpty($errorMessage)
            TransactionId = $transactionId
            LatencyMs = [Math]::Round($requestTimer.Elapsed.TotalMilliseconds, 2)
            Error = $errorMessage
          }
        }
      }
    }

    Wait-Job -Job $jobs | Out-Null
    foreach ($job in $jobs) {
      foreach ($result in (Receive-Job -Job $job)) {
        $allResults.Add($result)
      }
    }
  } finally {
    $timer.Stop()
    if ($jobs.Count -gt 0) {
      Remove-Job -Job $jobs -Force -ErrorAction SilentlyContinue
    }
  }

  $stageResults = @($allResults | Where-Object { $_.Stage -eq $Name })
  foreach ($result in $stageResults) {
    if ($result.TransactionId) {
      $createdTransactionIds.Add($result.TransactionId)
    }
  }
  $successful = @($stageResults | Where-Object { $_.Success })
  $failed = @($stageResults | Where-Object { -not $_.Success })
  $latencies = @($successful | ForEach-Object { [double]$_.LatencyMs } | Sort-Object)
  $p95 = if ($latencies.Count) { $latencies[[Math]::Max(0, [Math]::Ceiling($latencies.Count * 0.95) - 1)] } else { 0 }
  $p99 = if ($latencies.Count) { $latencies[[Math]::Max(0, [Math]::Ceiling($latencies.Count * 0.99) - 1)] } else { 0 }
  $tps = if ($timer.Elapsed.TotalSeconds -gt 0) {
    [Math]::Round($successful.Count / $timer.Elapsed.TotalSeconds, 2)
  } else {
    0
  }
  $summary = [pscustomobject]@{
    Stage = $Name
    ConcurrentUsers = $ConcurrentUsers
    Requests = $stageResults.Count
    Successful = $successful.Count
    Failed = $failed.Count
    TPS = $tps
    P95Milliseconds = $p95
    P99Milliseconds = $p99
    DurationSeconds = [Math]::Round($timer.Elapsed.TotalSeconds, 2)
  }
  Write-Host ($summary | Format-List | Out-String)
  if ($failed.Count -gt 0) {
    $failed | ForEach-Object { Write-Host "  Failed $($_.Kind): $($_.Error)" }
  }
  if (-not (Test-Path $summaryPath)) {
    $summary | Export-Csv -Path $summaryPath -NoTypeInformation
  } else {
    $summary | Export-Csv -Path $summaryPath -NoTypeInformation -Append
  }
  Write-ResourceSnapshot -Label "$Name after"
  return ($failed.Count -eq 0)
}

Start-Transcript -Path $transcriptPath -Force | Out-Null
$loadFailed = $false
try {
  Write-Output "Load test results: $transcriptPath"
  Write-Output "CSV summary: $summaryPath"
  Write-Output 'Run only against a test environment; this test creates and then deletes transactions.'

  if (-not (Invoke-LoadStage -Name 'baseline' -ConcurrentUsers $Users)) {
    $loadFailed = $true
  }
  if (-not (Invoke-LoadStage -Name 'double-load' -ConcurrentUsers ($Users * 2))) {
    $loadFailed = $true
  }
} finally {
  $cleanupFailures = 0
  foreach ($transactionId in $createdTransactionIds | Select-Object -Unique) {
    try {
      Invoke-RestMethod -Uri "$GatewayUrl/api/transacciones/$transactionId" `
        -Method Delete -TimeoutSec 60 | Out-Null
    } catch {
      $cleanupFailures++
      Write-Warning "Could not clean test transaction $transactionId`: $($_.Exception.Message)"
    }
  }
  Write-Output "Cleaned up $($createdTransactionIds.Count - $cleanupFailures) of $($createdTransactionIds.Count) successful test transactions."
  if ($cleanupFailures -gt 0) {
    Write-Warning 'Some test transactions may remain; inspect the listed IDs before retrying.'
  }
  Stop-Transcript | Out-Null
}

if ($loadFailed) {
  throw 'One or more load-test requests failed. Review the transcript and CSV before drawing conclusions.'
}
