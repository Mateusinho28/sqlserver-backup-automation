/* =====================================================================
   Tabela de log da transferencia de backups para a NAS.
   Criar no banco administrativo (ex.: DBA_Admin) da instancia de producao.
   O script Transfer-BackupsToNAS.ps1 grava uma linha por execucao.
   ===================================================================== */

IF DB_ID('DBA_Admin') IS NULL
    CREATE DATABASE DBA_Admin;
GO

USE DBA_Admin;
GO

IF OBJECT_ID('dbo.BackupTransferLog', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.BackupTransferLog
    (
        Id              INT IDENTITY(1,1) NOT NULL
            CONSTRAINT PK_BackupTransferLog PRIMARY KEY CLUSTERED,
        DataHora        DATETIME2(0)  NOT NULL
            CONSTRAINT DF_BackupTransferLog_DataHora DEFAULT (SYSDATETIME()),
        Status          VARCHAR(10)   NOT NULL,   -- OK | ALERTA | ERRO
        Detalhes        NVARCHAR(1000)    NULL,
        RemovidosLocal  INT           NOT NULL
            CONSTRAINT DF_BackupTransferLog_RemLocal DEFAULT (0),
        RemovidosNas    INT           NOT NULL
            CONSTRAINT DF_BackupTransferLog_RemNas   DEFAULT (0),
        DuracaoSeg      INT           NOT NULL
            CONSTRAINT DF_BackupTransferLog_Duracao  DEFAULT (0)
    );

    CREATE INDEX IX_BackupTransferLog_DataHora
        ON dbo.BackupTransferLog (DataHora DESC) INCLUDE (Status);
END
GO

/* Consultas uteis --------------------------------------------------- */

-- Ultimas 30 execucoes
SELECT TOP (30) DataHora, Status, DuracaoSeg, RemovidosLocal, RemovidosNas, Detalhes
FROM   dbo.BackupTransferLog
ORDER  BY DataHora DESC;

-- Execucoes com problema nos ultimos 15 dias
SELECT DataHora, Status, Detalhes
FROM   dbo.BackupTransferLog
WHERE  Status <> 'OK'
  AND  DataHora >= DATEADD(DAY, -15, SYSDATETIME())
ORDER  BY DataHora DESC;

-- Nao rodou hoje? (a ausencia de linha e o alerta)
SELECT CASE WHEN EXISTS (SELECT 1 FROM dbo.BackupTransferLog
                         WHERE CAST(DataHora AS DATE) = CAST(SYSDATETIME() AS DATE))
            THEN 'Executou hoje' ELSE 'NAO EXECUTOU HOJE' END AS Situacao;
