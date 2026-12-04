# Prueba de carga concurrente de POST /api/v1/predict con el generador en Go (cmd/loadtest),
# ejecutado como contenedor dentro de la red de Docker: 10, 50 y 100 clientes simultáneos.
# Borra solo claves tb2:pred:* antes de la corrida; cada nivel usa un año válido distinto,
# mide 600 misses de Redis y repite esas 600 consultas como hits de caché.
param([string]$Niveles = "10,50,100")
. "$PSScriptRoot\_comun.ps1"

$nivelesParseados = @($Niveles.Split(",") | ForEach-Object {
    $valor = 0
    if (-not [int]::TryParse($_.Trim(), [ref]$valor) -or $valor -lt 1) {
        throw "Nivel de concurrencia inválido: '$_'"
    }
    $valor
})
if ($nivelesParseados.Count -eq 0) { throw "Indique al menos un nivel de concurrencia." }

$primerAnio = 2027 - $nivelesParseados.Count
if ($primerAnio -lt 2018) { throw "Hay más niveles que años permitidos para la prueba (2018-2026)." }

docker compose --profile herramientas build loadtest
if ($LASTEXITCODE -ne 0) { throw "No se pudo construir el generador de carga." }

Write-Host "Limpiando únicamente las claves de caché de predicciones (tb2:pred:*)..." -ForegroundColor Cyan
$envs = Read-DotEnv
if (-not $envs["REDIS_PASSWORD"]) { throw "No se encuentra REDIS_PASSWORD en .env." }
$redisCliAuthAnterior = $env:REDISCLI_AUTH
$env:REDISCLI_AUTH = $envs["REDIS_PASSWORD"]
try {
    $keys = @(docker compose exec -T -e REDISCLI_AUTH redis redis-cli --user tb2app --scan --pattern "tb2:pred:*")
    if ($LASTEXITCODE -ne 0) { throw "No se pudieron listar las claves de predicción en Redis." }
    $clavesEliminadas = 0
    for ($i = 0; $i -lt $keys.Count; $i += 150) {
        $fin = [Math]::Min($i + 149, $keys.Count - 1)
        $lote = @($keys[$i..$fin])
        $delArgs = @("compose", "exec", "-T", "-e", "REDISCLI_AUTH", "redis", "redis-cli", "--user", "tb2app", "DEL") + $lote
        $deleted = & docker @delArgs
        if ($LASTEXITCODE -ne 0) { throw "No se pudieron eliminar las claves de predicción en Redis." }
        $clavesEliminadas += [int]($deleted | Select-Object -Last 1)
    }
    $remaining = @(docker compose exec -T -e REDISCLI_AUTH redis redis-cli --user tb2app --scan --pattern "tb2:pred:*")
    if ($LASTEXITCODE -ne 0) { throw "No se pudo verificar la limpieza de la caché de predicciones." }
    if ($remaining.Count -gt 0) { throw "Redis aún contiene $($remaining.Count) claves tb2:pred:*." }
}
finally {
    if ($null -eq $redisCliAuthAnterior) {
        Remove-Item Env:\REDISCLI_AUTH -ErrorAction SilentlyContinue
    } else {
        $env:REDISCLI_AUTH = $redisCliAuthAnterior
    }
}
Write-Host ("Claves de predicción eliminadas: {0}" -f $clavesEliminadas) -ForegroundColor DarkGray

Write-Host "Generador de carga en Go (goroutines como clientes) contra el coordinador..." -ForegroundColor Cyan
$json = docker compose --profile herramientas run --rm -T loadtest -url http://coordinator:8080 -levels ($nivelesParseados -join ",") -year $primerAnio
if ($LASTEXITCODE -ne 0) { throw "La prueba de carga falló" }
$texto = ($json | Out-String)
$rep = $texto | ConvertFrom-Json
$rep | Add-Member -NotePropertyName cacheReset -NotePropertyValue ([ordered]@{
    pattern = "tb2:pred:*"
    deletedKeys = $clavesEliminadas
    verification = "cero claves coincidentes después de la limpieza"
    firstYear = $primerAnio
})
$rep | Add-Member -NotePropertyName entorno -NotePropertyValue (Get-Entorno)

foreach ($grupo in ($rep.results | Group-Object clients)) {
    $cold = $grupo.Group | Where-Object { $_.scenario -like "cluster*" } | Select-Object -First 1
    $warm = $grupo.Group | Where-Object { $_.scenario -like "cache*" } | Select-Object -First 1
    if (-not $cold -or -not $warm) { throw "Faltan resultados frío/caliente para $($grupo.Name) clientes." }
    if ($cold.requests -ne 600 -or $cold.ok -ne 600 -or $cold.errors -ne 0 -or $cold.fromCache -ne 0) {
        throw "El escenario frío con $($grupo.Name) clientes no fue válido: esperados $($cold.requests) OK y 0 desde caché; observados OK=$($cold.ok), errores=$($cold.errors), desde caché=$($cold.fromCache)."
    }
    if ($cold.pctUnder100ms -ne 100 -or $cold.p99Ms -ge 100) {
        throw "El escenario frío con $($grupo.Name) clientes superó el límite de latencia: p99=$($cold.p99Ms) ms, porcentaje bajo 100 ms=$($cold.pctUnder100ms)%."
    }
    if ($warm.requests -ne 600 -or $warm.ok -ne 600 -or $warm.errors -ne 0 -or $warm.fromCache -ne 600) {
        throw "El escenario de caché con $($grupo.Name) clientes no fue válido: esperados $($warm.requests) OK desde caché; observados OK=$($warm.ok), errores=$($warm.errors), desde caché=$($warm.fromCache)."
    }
    if ($warm.pctUnder100ms -ne 100 -or $warm.p99Ms -ge 100) {
        throw "El escenario de caché con $($grupo.Name) clientes superó el límite de latencia: p99=$($warm.p99Ms) ms, porcentaje bajo 100 ms=$($warm.pctUnder100ms)%."
    }
}

$rep.results | Select-Object scenario, clients, ok, errors, throughputRps, p50Ms, p95Ms, p99Ms, maxMs, pctUnder100ms | Format-Table -AutoSize
$peorFrio = ($rep.results | Where-Object { $_.scenario -like "cluster*" } | Measure-Object -Property p99Ms -Maximum).Maximum
$peorCaliente = ($rep.results | Where-Object { $_.scenario -like "cache*" } | Measure-Object -Property p99Ms -Maximum).Maximum
Write-Host ("Peor p99 frío: {0} ms; peor p99 caché: {1} ms (límite del enunciado: 100 ms)" -f $peorFrio, $peorCaliente) -ForegroundColor Green
Save-Json $rep "08_carga_api.json"
Save-Csv ($rep.results | Select-Object scenario, clients, requests, ok, errors, fromCache, durationS, throughputRps, avgMs, p50Ms, p95Ms, p99Ms, maxMs, serverP50Ms, serverP99Ms, pctUnder100ms) "08_carga_api.csv"
