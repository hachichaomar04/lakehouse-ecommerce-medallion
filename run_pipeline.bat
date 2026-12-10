@echo off
REM =====================================================================================
REM run_pipeline.bat - PARTIE 6 : orchestration du pipeline Medallion
REM
REM   01_bronze.sql -> 01b_bronze_stream.sql -> 02_silver.sql -> 02b_quality_gate.sql -> 03_gold.sql
REM
REM Usage :
REM   run_pipeline.bat          seuil de quarantaine = 5 %% (enonce)
REM   run_pipeline.bat 20       seuil de quarantaine = 20 %%
REM
REM Codes retour : 0 = succes, 1 = erreur technique, 2 = seuil de quarantaine depasse
REM
REM Configuration par variables d'environnement (valeurs par defaut entre crochets) :
REM   PSQL [C:\Program Files\PostgreSQL\18\bin\psql.exe]  PGHOST [localhost]
REM   PGPORT [5432]  PGUSER [postgres]  QUARANTINE_THRESHOLD [5]
REM Mot de passe : PGPASSWORD, fichier pgpass.conf, ou saisie masquee unique au demarrage.
REM Aucun mot de passe n'est ecrit dans ce fichier ni dans les journaux.
REM =====================================================================================
setlocal EnableExtensions
chcp 65001 > nul

REM Toujours s'executer depuis la racine du projet (les \copy utilisent des chemins relatifs)
cd /d "%~dp0"

if not defined PSQL set "PSQL=C:\Program Files\PostgreSQL\18\bin\psql.exe"
if not defined PGHOST set "PGHOST=localhost"
if not defined PGPORT set "PGPORT=5432"
if not defined PGUSER set "PGUSER=postgres"
if not defined QUARANTINE_THRESHOLD set "QUARANTINE_THRESHOLD=5"
if not "%~1"=="" set "QUARANTINE_THRESHOLD=%~1"
set "PGCLIENTENCODING=UTF8"

if not exist "%PSQL%" (
    echo [ERREUR] psql introuvable : "%PSQL%"
    echo          Definissez la variable PSQL avec le chemin complet de psql.exe
    exit /b 1
)

REM Saisie masquee du mot de passe, une seule fois, gardee en memoire pour cette execution
if not defined PGPASSWORD if not exist "%APPDATA%\postgresql\pgpass.conf" (
    for /f "usebackq delims=" %%p in (`powershell -NoProfile -Command "$s = Read-Host -AsSecureString 'Mot de passe PostgreSQL (%PGUSER%)'; [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($s))"`) do set "PGPASSWORD=%%p"
)

REM Journal horodate de l'execution
if not exist logs mkdir logs
for /f %%t in ('powershell -NoProfile -Command "Get-Date -Format yyyyMMdd_HHmmss"') do set "RUN_TS=%%t"
set "LOG=logs\pipeline_%RUN_TS%.log"

echo =====================================================================
echo  Pipeline Lakehouse vente_dw - %RUN_TS%
echo  Serveur %PGUSER%@%PGHOST%:%PGPORT%  -  seuil quarantaine %QUARANTINE_THRESHOLD%%%
echo  Journal : %LOG%
echo =====================================================================
echo Pipeline %RUN_TS% - seuil %QUARANTINE_THRESHOLD%%% > "%LOG%"

call :step "1/5 Bronze batch (CSV)"           postgres sql\01_bronze.sql        || goto :fail
call :step "2/5 Bronze micro-batch (flux web)" vente_dw sql\01b_bronze_stream.sql || goto :fail
call :step "3/5 Silver (nettoyage, SCD2)"     vente_dw sql\02_silver.sql        || goto :fail
call :step "4/5 Quality gate"                 vente_dw sql\02b_quality_gate.sql || goto :gate_failed
call :step "5/5 Gold (modele en etoile)"      vente_dw sql\03_gold.sql          || goto :fail

echo =====================================================================
echo  SUCCES : pipeline termine, Gold est a jour pour Power BI.
echo =====================================================================
echo SUCCES >> "%LOG%"
endlocal & exit /b 0

:gate_failed
echo.
echo =====================================================================
echo  ECHEC QUALITE : taux de quarantaine superieur a %QUARANTINE_THRESHOLD%%%.
echo  Gold n'a PAS ete mis a jour (il garde son dernier etat valide).
echo  Detail : table silver.quarantine, colonne raison_rejet.
echo  Pour relancer avec un seuil justifie : run_pipeline.bat 20
echo =====================================================================
powershell -NoProfile -Command "Get-Content -LiteralPath '%LOG%' -Encoding UTF8 | Select-Object -Skip ((Select-String -LiteralPath '%LOG%' -Pattern '4/5 Quality gate' -SimpleMatch | Select-Object -First 1).LineNumber) | Where-Object { $_ -notmatch '^psql:|^CONTEXT:|^\s*$' } | ForEach-Object { '  ' + $_ }"
echo ECHEC_QUALITE >> "%LOG%"
endlocal & exit /b 2

:fail
echo.
echo =====================================================================
echo  ECHEC TECHNIQUE : voir les dernieres lignes du journal ci-dessous.
echo =====================================================================
powershell -NoProfile -Command "Get-Content -LiteralPath '%LOG%' -Encoding UTF8 -Tail 15"
echo ECHEC_TECHNIQUE >> "%LOG%"
endlocal & exit /b 1

REM -------------------------------------------------------------------------------------
REM :step "libelle" base fichier.sql  -> execute un script, journalise, renvoie son code
REM -------------------------------------------------------------------------------------
:step
echo [%time:~0,8%] %~1 ...
echo. >> "%LOG%"
echo ===== [%time:~0,8%] %~1 : %3 ===== >> "%LOG%"
"%PSQL%" -X -q -w -h "%PGHOST%" -p "%PGPORT%" -U "%PGUSER%" -d %2 -v seuil=%QUARANTINE_THRESHOLD% -f %3 >> "%LOG%" 2>&1
if errorlevel 1 (
    echo [%time:~0,8%]    KO
    exit /b 1
)
echo [%time:~0,8%]    OK
exit /b 0
