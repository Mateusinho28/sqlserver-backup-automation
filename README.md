# SQL Server Backup Automation — cópia verificada para NAS

Script em PowerShell que leva os backups de um SQL Server de produção (~115 GB em 3 bancos + bancos de sistema) para uma NAS, com **verificação antes de apagar**, retenção separada nos dois lados e log auditável em tabela. Roda sozinho todo dia via SQL Server Agent.

> Projeto de portfólio: IPs, nomes de instância, de bancos e de domínio são fictícios. A arquitetura, a lógica e as decisões técnicas são reais, extraídas de uma automação em produção desde julho/2026.

## Problema que resolve

O ambiente tinha backup local (Full diário + log de 30 em 30 minutos), mas a cópia para fora do servidor era **manual**. Na prática isso significa:

- **Cópia dependente de alguém lembrar.** Se ninguém copiar, o RPO de 30 minutos vale nada: o único jogo de backups está no mesmo servidor que pode morrer.
- **Sem retenção.** O disco local enche até o backup começar a falhar; a NAS acumula indefinidamente até encher também.
- **Apagar no escuro.** Limpeza manual do disco local apaga arquivos que talvez não tenham chegado à NAS — descobre-se na hora do restore.
- **Sem trilha.** Não dá para responder "o backup de terça foi para a NAS?" sem ir olhar pasta por pasta.

## Como funciona

```
C:\BackupDataBase\                        \\NAS\Volume_1\Arquivos\BackupDataBase\
  AppDB\Full\*.bak      --- robocopy -->     AppDB\Full\*.bak
  AppDB\Zip\*.zip       --- robocopy -->     AppDB\Zip\*.zip
  AppDB\Log\*.trn       (não sobe: já está dentro do Zip do dia)
  SystemDB\*.bak        --- robocopy -->     SystemDB\*.bak
       |                                          |
  retenção 2 dias                            retenção 60 dias
  (só apaga o que já                         (janela de restore
   está confirmado na NAS)                    fora do servidor)
```

1. **Autentica na NAS** com credencial cifrada em arquivo (AES), montando um `PSDrive` — não depende do cofre do `cmdkey`.
2. **Testa o caminho da NAS.** Se estiver inacessível, **aborta sem apagar nada local** e sai com código 1 para o job falhar visivelmente.
3. Para cada banco e cada subpasta (`Full`, `Zip`), **copia com `robocopy`** apenas o que é novo ou mudou.
4. **Retenção local (2 dias):** só remove um arquivo depois de conferir que o **mesmo nome existe na NAS com o mesmo tamanho**. Não confirmou, não apaga — fica o aviso no log.
5. **Retenção na NAS (60 dias):** remove o que passou da janela.
6. **Registra a execução** (status, duração, quantos arquivos saíram de cada lado) em `dbo.BackupTransferLog`, no banco administrativo.
7. **Código de saída** 0/1, para o SQL Server Agent marcar o job como sucesso ou falha.

## Estrutura do repositório

| Arquivo | O que é |
|---|---|
| `Transfer-BackupsToNAS.ps1` | O script principal, executado pelo job diário. |
| `New-NasCredential.ps1` | Gera `nas.key` + `nas.cred` (roda uma vez, no servidor) e restringe o NTFS da pasta. |
| `sql/BackupTransferLog.sql` | DDL da tabela de log + consultas de acompanhamento. |

## Como usar

**1. Criar a credencial da NAS (uma vez, no servidor):**

```powershell
.\New-NasCredential.ps1 -SecretsDir 'C:\Scripts\Secrets' -ServiceAccount 'DOMINIO\svc_sqlagent'
```

**2. Criar a tabela de log:** rodar `sql/BackupTransferLog.sql` na instância de produção.

**3. Ajustar o bloco de configuração** no topo de `Transfer-BackupsToNAS.ps1`: `$LocalRoot`, `$NasRoot`, `$Bancos`, as retenções e a instância SQL.

**4. Testar manualmente** com uma retenção local alta (ex.: `$RetencaoLocalDias = 999`), para ver a cópia acontecer sem nenhuma remoção:

```powershell
.\Transfer-BackupsToNAS.ps1
```

**5. Agendar** como step do tipo *PowerShell* num job do SQL Server Agent (aqui: diário às 00:30, depois da janela de Full):

```powershell
& C:\Scripts\Transfer-BackupsToNAS.ps1
```

## Decisões técnicas

**Nunca `/MIR`.** Espelhamento parece a escolha óbvia para "sincronizar pastas", mas o destino tem retenção de 60 dias e a origem tem 2. Um `/MIR` apagaria 58 dias de backup na NAS na primeira execução. O script copia incremental e faz a limpeza dos dois lados por regra de idade, cada lado com a sua.

**Só apaga local o que está confirmado na NAS.** A checagem é existência + tamanho idêntico. Não é um hash — comparar hash de arquivos de dezenas de GB através de uma NAS lenta custaria mais que a própria cópia —, mas é suficiente para o que se quer evitar: apagar local um arquivo que nunca subiu ou que subiu truncado. Na dúvida, o script prefere ocupar disco a perder backup.

**Credencial em arquivo AES, e não DPAPI nem `cmdkey`.** Este foi o ponto que mais custou tempo. O job roda numa sessão batch sob a conta de serviço do SQL Agent: nessa sessão o cofre do `cmdkey` **não está disponível**, e `ConvertFrom-SecureString` sem `-Key` usa DPAPI, que amarra o segredo ao usuário que o gerou. A solução é chave AES explícita + `New-PSDrive -Credential`, com a pasta de segredos fechada no NTFS para a conta de serviço.

**`/COPY:DT /DCOPY:DT`, nunca `/COPY:DAT`.** A NAS roda um Samba antigo que recusa mudança de atributos via SMB; com `/COPY:DAT` o robocopy retorna erro em arquivos que na verdade copiou. Copiar dados + timestamps e abrir mão de atributos e ACL resolve — a ACL da NAS não é gerenciada pelo domínio de qualquer forma.

**Falha na NAS aborta antes da retenção.** A ordem das etapas é deliberada: verifica destino → copia → só então limpa. Qualquer erro no `robocopy` daquele conjunto (código ≥ 8) marca o conjunto como falho e **pula a limpeza local dele**, sem interromper os outros bancos.

**Log em tabela, não só em arquivo.** O `.log` em disco serve para investigar uma execução; a tabela serve para responder perguntas de rotina ("falhou alguma vez este mês?", "quanto tempo costuma levar?") e, principalmente, para detectar o silêncio — se não existe linha de hoje, o job não rodou, e essa é a falha que passa despercebida por semanas.

**Bancos de sistema entram no laço.** `master`, `model` e `msdb` são gerados pelo job de manutenção numa estrutura de pasta diferente (sem subpastas `Full`/`Zip`) e por isso ficaram de fora da primeira versão — descoberto depois, em conferência. Restaurar um servidor sem o `msdb` significa remontar jobs, operadores e histórico na mão.

**Assinatura digital.** No ambiente original há GPO `AllSigned` para PowerShell; `-ExecutionPolicy Bypass` não a contorna, e um script não assinado trava num prompt invisível em execução não interativa. O script de produção é assinado por uma CA interna, e o certificado precisa estar em *Trusted Publishers* da máquina. A assinatura foi removida desta versão pública.

## Requisitos

- Windows Server 2016+ / PowerShell 5.1
- SQL Server com Agent (o script em si não depende do SQL: pode ser agendado no Task Scheduler, bastando desligar `$LogarNoSql`)
- Compartilhamento SMB acessível por um usuário local da NAS

## Licença

MIT — veja [LICENSE](LICENSE).
