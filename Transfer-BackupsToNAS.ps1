<#
=====================================================================
 Transfer-BackupsToNAS.ps1
 ---------------------------------------------------------------------
 Copia os backups FULL (.bak) e ZIP de log do servidor de producao
 para a NAS, com verificacao, e aplica retencao:
     - LOCAL: mantem 2 dias (apaga so o que JA esta na NAS)
     - NAS  : mantem 60 dias
 A pasta Log (arquivos .trn crus) NAO vai para a NAS, pois o Zip
 ja contem todos os logs do dia.
 NUNCA usa /MIR (mirror apagaria os 60 dias da NAS).
=====================================================================
#>

# ============================ CONFIGURACAO ============================
$LocalRoot = 'C:\BackupDataBase'
$NasRoot   = '\\10.0.0.50\Volume_1\Arquivos\BackupDataBase'
$NasHost   = '10.0.0.50'
$NasShare  = "\\$NasHost\Volume_1"

# Credencial da NAS via arquivo criptografado (o cofre do cmdkey nao fica
# disponivel em sessao batch do SQL Agent, entao autenticamos explicitamente)
$NasUser     = 'Backup'
$NasKeyFile  = 'C:\Scripts\Secrets\nas.key'
$NasCredFile = 'C:\Scripts\Secrets\nas.cred'

# Bancos a transferir. Para cada um copia Full (*.bak) e Zip (*.zip)
# se a subpasta existir. Para incluir HOMOLOGACAO no futuro, adicione aqui.
$Bancos = @('AppDB', 'AppDB_ANS', 'AppAux', 'SystemDB')

# Subpasta -> mascara de arquivo que sera sincronizada
$SubPastas = [ordered]@{
    'Full' = '*.bak'
    'Zip'  = '*.zip'
}

$RetencaoLocalDias = 2
$RetencaoNasDias   = 60

$LogDir  = 'C:\Scripts\Logs'
$LogFile = Join-Path $LogDir ("TransferNAS_{0}.log" -f (Get-Date -Format 'yyyyMMdd'))

# --- Log opcional na tabela do banco administrativo ---
# Crie a tabela com o DDL em sql\BackupTransferLog.sql e ajuste o nome do
# banco abaixo. Se nao quiser esse log, deixe $LogarNoSql = $false.
$LogarNoSql  = $true
$SqlInstance = 'localhost\SQLPROD'  # instancia nomeada
$SqlAdminDb  = 'DBA_Admin'          # banco administrativo
# =====================================================================


# --------------------------- FUNCOES ---------------------------------
function Write-Log {
    param([string]$Msg, [string]$Nivel = 'INFO')
    $linha = "{0} [{1}] {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Nivel, $Msg
    Write-Output $linha
    Add-Content -Path $LogFile -Value $linha -Encoding UTF8
}

function Write-SqlLog {
    param(
        [string]$Status,
        [string]$Detalhes,
        [int]$RemovidosLocal,
        [int]$RemovidosNas,
        [int]$DuracaoSeg
    )
    if (-not $LogarNoSql) { return }
    try {
        $cs = "Server=$SqlInstance;Database=$SqlAdminDb;Integrated Security=SSPI;TrustServerCertificate=True;"
        $conn = New-Object System.Data.SqlClient.SqlConnection $cs
        $conn.Open()
        $cmd = $conn.CreateCommand()
        $cmd.CommandText = @"
INSERT INTO dbo.BackupTransferLog (Status, Detalhes, RemovidosLocal, RemovidosNas, DuracaoSeg)
VALUES (@s, @d, @rl, @rn, @dur);
"@
        [void]$cmd.Parameters.AddWithValue('@s',   $Status)
        [void]$cmd.Parameters.AddWithValue('@d',   $Detalhes)
        [void]$cmd.Parameters.AddWithValue('@rl',  $RemovidosLocal)
        [void]$cmd.Parameters.AddWithValue('@rn',  $RemovidosNas)
        [void]$cmd.Parameters.AddWithValue('@dur', $DuracaoSeg)
        [void]$cmd.ExecuteNonQuery()
        $conn.Close()
    }
    catch {
        Write-Log "Falha ao gravar log no SQL: $($_.Exception.Message)" 'AVISO'
    }
}
# ---------------------------------------------------------------------


# Garante a pasta de log
if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }

$sw = [System.Diagnostics.Stopwatch]::StartNew()
Write-Log "==== INICIO da transferencia de backups para a NAS ===="

# Autentica explicitamente na NAS (sessao batch do SQL Agent nao acessa o cofre do cmdkey)
try {
    Get-SmbMapping -RemotePath $NasShare -ErrorAction SilentlyContinue | Remove-SmbMapping -Force -ErrorAction SilentlyContinue

    $key       = Get-Content $NasKeyFile
    $securePwd = Get-Content $NasCredFile | ConvertTo-SecureString -Key $key
    $nasCred   = New-Object System.Management.Automation.PSCredential($NasUser, $securePwd)

    New-PSDrive -Name 'NASBK' -PSProvider FileSystem -Root $NasShare -Credential $nasCred -Scope Global -ErrorAction Stop | Out-Null
    Write-Log "Autenticado na NAS com sucesso via credencial armazenada."
}
catch {
    Write-Log "Falha ao autenticar na NAS: $($_.Exception.Message)" 'ERRO'
    Write-SqlLog -Status 'ERRO' -Detalhes "Falha autenticacao NAS: $($_.Exception.Message)" -RemovidosLocal 0 -RemovidosNas 0 -DuracaoSeg ([int]$sw.Elapsed.TotalSeconds)
    exit 1
}

# Verifica conectividade com a NAS antes de qualquer coisa
if (-not (Test-Path $NasRoot)) {
    Write-Log "NAS inacessivel em $NasRoot. Abortando SEM apagar nada local." 'ERRO'
    Write-SqlLog -Status 'ERRO' -Detalhes "NAS inacessivel: $NasRoot" -RemovidosLocal 0 -RemovidosNas 0 -DuracaoSeg ([int]$sw.Elapsed.TotalSeconds)
    exit 1
}
Write-Log "NAS acessivel: $NasRoot"

$erroGeral      = $false
$removidosLocal = 0
$removidosNas   = 0

foreach ($banco in $Bancos) {
    foreach ($sub in $SubPastas.Keys) {

        $mask = $SubPastas[$sub]

        if ($banco -eq 'SystemDB') {
            # Backups de sistema (master/model/msdb) sao gerados pelo job de manutencao
            # direto em C:\BackupDataBase\SystemDB\*.bak, sem subpasta Full/Zip
            if ($sub -ne 'Full') { continue }
            $origem  = Join-Path $LocalRoot $banco
            $destino = Join-Path $NasRoot   $banco
        }
        else {
            $origem  = Join-Path (Join-Path $LocalRoot $banco) $sub
            $destino = Join-Path (Join-Path $NasRoot   $banco) $sub
        }

        if (-not (Test-Path $origem)) {
            Write-Log "Origem nao existe, pulando: $origem" 'AVISO'
            continue
        }
        if (-not (Test-Path $destino)) {
            New-Item -ItemType Directory -Path $destino -Force | Out-Null
            Write-Log "Criada pasta de destino na NAS: $destino"
        }

        Write-Log "Copiando $origem ($mask)  ->  $destino"

        # robocopy: copia novos/alterados, pula identicos, SEM /MIR.
        # /COPY:DT /DCOPY:DT = dados+timestamps, SEM atributos (NAS Samba antiga
        # nega "Changing File Attributes" via SMB) e SEM ACL (NAS nao suporta)
        # /R:3 /W:15 = 3 tentativas, 15s de espera (NAS lenta)
        $rcLog = Join-Path $LogDir ("robocopy_{0}_{1}.log" -f $banco, $sub)
        robocopy $origem $destino $mask /COPY:DT /DCOPY:DT /R:3 /W:15 /NP /NDL /TEE /LOG+:"$rcLog" | Out-Null
        $rc = $LASTEXITCODE

        # robocopy: 0-7 = OK | 8 ou mais = falha
        if ($rc -ge 8) {
            Write-Log "FALHA no robocopy de $origem (codigo $rc). NAO vou apagar local deste conjunto." 'ERRO'
            $erroGeral = $true
            continue
        }
        Write-Log "Robocopy OK em $origem (codigo $rc)."

        # ---- Retencao LOCAL: apaga > N dias, SO o que ja esta na NAS (existencia + tamanho) ----
        $limiteLocal = (Get-Date).AddDays(-$RetencaoLocalDias)
        Get-ChildItem -Path $origem -File -Filter $mask |
            Where-Object { $_.LastWriteTime -lt $limiteLocal } |
            ForEach-Object {
                $arqNas  = Join-Path $destino $_.Name
                $nasItem = Get-Item $arqNas -ErrorAction SilentlyContinue
                if ($nasItem -and $nasItem.Length -eq $_.Length) {
                    Remove-Item $_.FullName -Force
                    Write-Log "Local removido (confirmado na NAS, >$RetencaoLocalDias dias): $($_.Name)"
                    $removidosLocal++
                }
                else {
                    Write-Log "NAO removido (ainda nao confirmado na NAS): $($_.Name)" 'AVISO'
                }
            }

        # ---- Retencao NAS: apaga > N dias ----
        $limiteNas = (Get-Date).AddDays(-$RetencaoNasDias)
        Get-ChildItem -Path $destino -File -Filter $mask |
            Where-Object { $_.LastWriteTime -lt $limiteNas } |
            ForEach-Object {
                Remove-Item $_.FullName -Force
                Write-Log "NAS removido (>$RetencaoNasDias dias): $($_.Name)"
                $removidosNas++
            }
    }
}

$sw.Stop()
$dur = [int]$sw.Elapsed.TotalSeconds

if ($erroGeral) {
    $status   = 'ALERTA'
    $detalhes = "Concluido COM falhas em algum conjunto. Verifique os logs robocopy_*.log."
    Write-Log "==== FIM com ALERTA. Removidos local=$removidosLocal, NAS=$removidosNas, duracao=${dur}s ====" 'AVISO'
}
else {
    $status   = 'OK'
    $detalhes = "Transferencia concluida sem falhas."
    Write-Log "==== FIM OK. Removidos local=$removidosLocal, NAS=$removidosNas, duracao=${dur}s ===="
}

Write-SqlLog -Status $status -Detalhes $detalhes -RemovidosLocal $removidosLocal -RemovidosNas $removidosNas -DuracaoSeg $dur

Remove-PSDrive -Name 'NASBK' -Force -ErrorAction SilentlyContinue

# Codigo de saida: 0 = ok, 1 = houve falha (para o SQL Agent marcar o job como falho)
if ($erroGeral) { exit 1 } else { exit 0 }
