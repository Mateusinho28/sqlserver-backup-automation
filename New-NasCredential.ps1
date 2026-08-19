<#
=====================================================================
 New-NasCredential.ps1
 ---------------------------------------------------------------------
 Gera os dois arquivos que o Transfer-BackupsToNAS.ps1 usa para
 autenticar na NAS a partir de uma sessao NAO interativa:

     nas.key  -> chave AES de 256 bits (32 bytes), em texto
     nas.cred -> a senha da NAS cifrada com essa chave

 Por que AES e nao DPAPI: ConvertFrom-SecureString sem -Key usa DPAPI,
 que amarra o segredo ao usuario que gerou. Como o script roda sob a
 conta de servico do SQL Server Agent, o arquivo tem que ser legivel
 por ESSA conta - por isso a chave e explicita.

 Rode UMA vez, no proprio servidor, e proteja a pasta com NTFS:
 leitura apenas para a conta de servico do SQL Agent e para os admins.
 Quem le nas.key + nas.cred recupera a senha em claro.
=====================================================================
#>

[CmdletBinding()]
param(
    [string]$SecretsDir = 'C:\Scripts\Secrets',
    [string]$ServiceAccount = 'DOMINIO\svc_sqlagent'
)

$keyFile  = Join-Path $SecretsDir 'nas.key'
$credFile = Join-Path $SecretsDir 'nas.cred'

if (-not (Test-Path $SecretsDir)) {
    New-Item -ItemType Directory -Path $SecretsDir -Force | Out-Null
}

if (Test-Path $keyFile) {
    throw "Ja existe $keyFile. Apague manualmente antes de gerar outra chave (a antiga deixa de decifrar o nas.cred)."
}

# Chave AES-256 aleatoria
$key = New-Object byte[] 32
[System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($key)
$key | Set-Content -Path $keyFile -Encoding UTF8

# Senha da NAS, digitada uma unica vez
$senha = Read-Host -AsSecureString "Senha do usuario da NAS"
$senha | ConvertFrom-SecureString -Key $key | Set-Content -Path $credFile -Encoding UTF8

# NTFS: so SYSTEM, Administradores e a conta de servico do SQL Agent
icacls $SecretsDir /inheritance:r | Out-Null
icacls $SecretsDir /grant:r "SYSTEM:(OI)(CI)F" "Administradores:(OI)(CI)F" "${ServiceAccount}:(OI)(CI)R" | Out-Null

Write-Host "Gerados:"
Write-Host "  $keyFile"
Write-Host "  $credFile"
Write-Host "Permissoes restritas a SYSTEM, Administradores e $ServiceAccount."

# Teste rapido: reconstroi a credencial do jeito que o script de producao faz
$k    = Get-Content $keyFile
$pwd  = Get-Content $credFile | ConvertTo-SecureString -Key $k
$cred = New-Object System.Management.Automation.PSCredential('Backup', $pwd)
Write-Host "Teste de leitura OK para o usuario '$($cred.UserName)'."
