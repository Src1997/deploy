# 验证 Windows 部署器的 env 补齐/CORS 追加语义（PS5.1+，无 Pester 依赖）。
$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts\_ps-common.ps1')
$pass = 0
$fail = 0
function Assert-True([string]$Label, [bool]$Condition) {
    if ($Condition) { Write-Host "[PASS] $Label"; $script:pass++ }
    else { Write-Host "[FAIL] $Label"; $script:fail++ }
}
$tmp = Join-Path $env:TEMP ('deploy-env-sync-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null
$envPath = Join-Path $tmp '.env'
[IO.File]::WriteAllText($envPath, "EA_MT5_PASSWORD_FERNET_KEY=existing-secret`r`nCORS_ORIGINS=https://old.example,http://127.0.0.1:5173`r`n", (New-Object Text.UTF8Encoding $false))

$added = @(Set-EnvMissingKeys -Path $envPath -Values @{
    EA_MT5_PASSWORD_FERNET_KEY = 'must-not-replace'
    NEW_EMPTY_KEY = 'new-value'
})
$raw = Read-TextFile $envPath
Assert-True 'existing non-empty secret is preserved' ($raw -match '(?m)^EA_MT5_PASSWORD_FERNET_KEY=existing-secret\r?$')
Assert-True 'missing key is appended' ($raw -match '(?m)^NEW_EMPTY_KEY=new-value$')
Assert-True 'added key is reported once' ($added.Count -eq 1 -and $added[0] -eq 'NEW_EMPTY_KEY')

$addedAgain = @(Set-EnvMissingKeys -Path $envPath -Values @{ NEW_EMPTY_KEY = 'new-value' })
Assert-True 'second run is idempotent' ($addedAgain.Count -eq 0)
Assert-True 'key occurs only once' (([regex]::Matches($raw, '(?m)^NEW_EMPTY_KEY=')).Count -eq 1)

$changed = Add-EnvListValues -Path $envPath -Key 'CORS_ORIGINS' -Values @('http://AI.feiyanea.com', 'http://204.12.234.50', 'http://AI.feiyanea.com')
Assert-True 'CORS reports changed' ($changed -eq $true)
$raw = Read-TextFile $envPath
Assert-True 'old CORS origin preserved' ($raw -match 'https://old\.example')
Assert-True 'new HTTP domain CORS added' ($raw -match 'http://AI\.feiyanea\.com')
Assert-True 'IP CORS added' ($raw -match 'http://204\.12\.234\.50')
$changedAgain = Add-EnvListValues -Path $envPath -Key 'CORS_ORIGINS' -Values @('http://AI.feiyanea.com')
Assert-True 'CORS second run reports unchanged' ($changedAgain -eq $false)

$emptyPath = Join-Path $tmp 'empty.env'
[IO.File]::WriteAllText($emptyPath, "EA_MT5_PASSWORD_FERNET_KEY=`r`n", (New-Object Text.UTF8Encoding $false))
$null = Set-EnvMissingKeys -Path $emptyPath -Values @{ EA_MT5_PASSWORD_FERNET_KEY = 'filled' }
Assert-True 'empty existing key is filled' ((Read-TextFile $emptyPath) -match '(?m)^EA_MT5_PASSWORD_FERNET_KEY=filled$')

Remove-Item $tmp -Recurse -Force
Write-Host "PASS=$pass FAIL=$fail"
if ($fail) { exit 1 }
