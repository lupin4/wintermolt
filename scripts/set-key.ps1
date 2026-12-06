# set-key.ps1 - save an Anthropic API key for wintermolt on Windows.
#
#   powershell -ExecutionPolicy Bypass -File scripts\set-key.ps1
#
# Asks for the key (hidden), checks it with Anthropic (free), and saves it to
# ~/.wintermolt/.env. A Windows ANTHROPIC_API_KEY variable beats that file, so
# the script offers to remove an old one.
param([securestring]$Key = (Read-Host 'Anthropic API key (hidden)' -AsSecureString))
$ErrorActionPreference = 'Stop'
$name = 'ANTHROPIC_API_KEY'

$plain = [Net.NetworkCredential]::new('', $Key).Password.Trim()
if ($plain -notmatch '^sk-ant-[\w-]+$') { Write-Host 'That is not an Anthropic API key (sk-ant-...). Nothing saved.'; exit 1 }

try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $null = Invoke-RestMethod 'https://api.anthropic.com/v1/models?limit=1' -Headers @{ 'x-api-key' = $plain; 'anthropic-version' = '2023-06-01' }
} catch {
    Write-Host "Anthropic did not accept the key: $($_.Exception.Message)"
    Write-Host 'Nothing saved.'
    exit 1
}

$userHome = if ($env:HOME) { $env:HOME } else { $env:USERPROFILE }
$file = Join-Path $userHome '.wintermolt\.env'
$null = New-Item -ItemType Directory -Force (Split-Path $file)
# Every other line is kept. No BOM: wintermolt would read it as part of line 1.
$lines = @(if (Test-Path $file) { [IO.File]::ReadAllLines($file) | Where-Object { $_ -notmatch "^\s*(export\s+)?$name\s*=" } })
[IO.File]::WriteAllLines($file, [string[]]($lines + "$name=$plain"), [Text.UTF8Encoding]::new($false))
Write-Host "The key works. Saved to $file"

$old = [Environment]::GetEnvironmentVariable($name, 'User')
if ($old -and $old -ne $plain) {
    Write-Host "Windows also has a different $name variable, and wintermolt would use that one."
    if ((Read-Host 'Remove the old variable? (y/n)') -eq 'y') {
        [Environment]::SetEnvironmentVariable($name, $null, 'User')
        Write-Host 'Removed. Open a new terminal before running wintermolt.'
    }
}
