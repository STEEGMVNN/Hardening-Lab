#Requires -Version 5.1
<#
===============================================================================
  Hardening-Lab · DEHARDENING SCRIPT (Active Directory domain controller)
  An open-source lab for learning system hardening
-------------------------------------------------------------------------------
  WHAT IT DOES: it seeds a small, DETERMINISTIC set of identity weaknesses in an
  Active Directory domain so you can practise the two classic Kerberos
  "roasting" attacks and then fix them:
     1. AS-REP roasting  -> a user that does not require Kerberos pre-auth
     2. Kerberoasting    -> a user account with an SPN, a weak password and RC4
     3. Over-privileged service account (member of Domain Admins)
     4. Kerberos auditing switched off (no 4768 / 4769 events)
  Every run creates the SAME accounts with the SAME passwords, so a guide or a
  class handout can name them. Each weakness maps to a row in the companion
  guide (docs/active-directory.md).

  WARNING: USE ONLY INSIDE AN ISOLATED LAB VM (Host-Only network) WITH A
  FRESH-INSTALL SNAPSHOT. Never run this on a real domain. To return to a safe
  state: restore the VM snapshot, or run the script again with -Undo.

  USAGE (PowerShell as Administrator):
      Set-ExecutionPolicy -Scope Process Bypass -Force

      # Step A (only if the server is not a domain controller yet):
      .\Deharden-ActiveDirectory.ps1 -NewForest lab.local [-DsrmPassword '...']
          installs AD DS, creates the forest and REBOOTS the server.

      # Step B (on the domain controller, after the reboot):
      .\Deharden-ActiveDirectory.ps1 [-Force]
          -Force   do not ask for confirmation (unattended mode)

      # Clean up the seeded weaknesses:
      .\Deharden-ActiveDirectory.ps1 -Undo

  Tested target: Windows Server 2019 (also expected to work on 2022 / 2025).
  Backups (audit policy) in:
      C:\deharden-backups-<date>
  Log of everything done in:
      C:\deharden-lab.log
===============================================================================
#>

[CmdletBinding()]
param(
    [switch]$Force,
    [switch]$Undo,
    [string]$NewForest,                 # e.g. lab.local -> promote this server first
    [string]$DsrmPassword,              # optional, for an unattended -NewForest (else it asks)
    [string]$AsrepUser   = 'jsmith',    # AS-REP roasting target
    [string]$AsrepPass   = 'Butterfly1',
    [string]$ServiceUser = 'svc_sql',   # Kerberoasting target
    [string]$ServicePass = 'Passw0rd'
)

$ErrorActionPreference = 'Continue'

# --- requires Administrator ---
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host "This script must be run as Administrator." -ForegroundColor Red
    exit 1
}

$ts        = Get-Date -Format 'yyyyMMdd-HHmmss'
$BackupDir = "C:\deharden-backups-$ts"
$Log       = "C:\deharden-lab.log"

# Both passwords are in rockyou.txt (Butterfly1 ~ line 36,000, Passw0rd ~ line 8,000)
# AND they satisfy the default Windows domain policy (7+ characters, complexity).
# That is the point: "compliant" is not the same as "uncrackable offline".

# Decoy users: ordinary accounts with long random passwords. They make the
# user list in the AS-REP exercise realistic (only one of them is roastable).
$DecoyUsers = @('mjones', 'alee', 'dbrown', 'kwilson')

# Kerberos audit subcategories, by GUID so it works on any OS language
$AuditKerbAS  = '{0CCE9242-69AE-11D9-BED3-505054503030}'   # Kerberos Authentication Service (4768)
$AuditKerbTGS = '{0CCE9240-69AE-11D9-BED3-505054503030}'   # Kerberos Service Ticket Operations (4769)

function Log  ($m){ $line="[{0}] {1}" -f (Get-Date -Format HH:mm:ss), $m; $line | Tee-Object -FilePath $Log -Append | Out-Null; Write-Host $line }
function Step ($m){ Write-Host ""; Write-Host "===== $m =====" -ForegroundColor Yellow; "===== $m =====" | Out-File $Log -Append }
function OK   ($m){ Write-Host "   [done] $m" -ForegroundColor Green; "   [done] $m" | Out-File $Log -Append }
function WarnMsg ($m){ Write-Host "   [warn] $m" -ForegroundColor Red;  "   [warn] $m" | Out-File $Log -Append }

function New-RandomPassword([int]$Length = 32) {
    $chars = [char[]]'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789!#%+=?@'
    $rng = New-Object System.Security.Cryptography.RNGCryptoServiceProvider
    $bytes = New-Object byte[] $Length
    $rng.GetBytes($bytes)
    # the fixed suffix guarantees the four character classes of the complexity rule
    (-join ($bytes | ForEach-Object { $chars[$_ % $chars.Length] })) + 'Aa1!'
}

function Test-IsDomainController {
    # DomainRole 4 = backup DC, 5 = primary DC
    return ((Get-CimInstance Win32_ComputerSystem).DomainRole -ge 4)
}

#==============================================================================
# STEP A) Promote this server to the first DC of a new forest (optional)
#==============================================================================
if ($NewForest) {
    if (Test-IsDomainController) {
        Write-Host "This server is already a domain controller. Run the script without -NewForest." -ForegroundColor Yellow
        exit 0
    }
    Write-Host ""
    Write-Host "Promoting this server to the first domain controller of '$NewForest'." -ForegroundColor Yellow
    Write-Host "Give the VM a fixed IP before you continue (a DC should not use DHCP)." -ForegroundColor Yellow
    Write-Host "The local Administrator becomes the DOMAIN Administrator (same password)." -ForegroundColor Yellow
    if ($DsrmPassword) { $dsrm = ConvertTo-SecureString $DsrmPassword -AsPlainText -Force }
    else { $dsrm = Read-Host "Directory Services Restore Mode (DSRM) password" -AsSecureString }
    $netbios = ($NewForest.Split('.')[0]).ToUpper()
    Install-WindowsFeature AD-Domain-Services -IncludeManagementTools | Out-Null
    Import-Module ADDSDeployment
    Install-ADDSForest -DomainName $NewForest -DomainNetbiosName $netbios `
        -InstallDns -SafeModeAdministratorPassword $dsrm -Force
    # Install-ADDSForest reboots the server. After the reboot, log in as
    # <NETBIOS>\Administrator and run the script again without -NewForest.
    exit 0
}

if (-not (Test-IsDomainController)) {
    Write-Host "This server is not a domain controller yet." -ForegroundColor Red
    Write-Host "Run first:  .\Deharden-ActiveDirectory.ps1 -NewForest lab.local" -ForegroundColor Red
    exit 1
}

Import-Module ActiveDirectory
$Domain = Get-ADDomain
$Fqdn   = $Domain.DNSRoot
$DaSid  = "$($Domain.DomainSID)-512"          # Domain Admins, by SID (any OS language)
$UsersOU = $Domain.UsersContainer

#==============================================================================
# UNDO) Remove the seeded weaknesses
#==============================================================================
if ($Undo) {
    Log "=== Undo started ($Fqdn) $ts ==="
    foreach ($u in @($AsrepUser, $ServiceUser) + $DecoyUsers) {
        if (Get-ADUser -Filter "SamAccountName -eq '$u'" -ErrorAction SilentlyContinue) {
            Remove-ADUser -Identity $u -Confirm:$false
            OK "user '$u' removed"
        }
    }
    $bak = Get-ChildItem 'C:\deharden-backups-*\auditpol-BEFORE.csv' -ErrorAction SilentlyContinue |
           Sort-Object LastWriteTime | Select-Object -First 1
    if ($bak) {
        auditpol /restore /file:"$($bak.FullName)" | Out-Null
        OK "audit policy restored from $($bak.FullName)"
    } else {
        auditpol /set /subcategory:"$AuditKerbAS"  /success:enable /failure:enable | Out-Null
        auditpol /set /subcategory:"$AuditKerbTGS" /success:enable /failure:enable | Out-Null
        OK "no backup found: Kerberos auditing (4768/4769) set to Success and Failure"
    }
    Log "=== Undo finished ==="
    exit 0
}

# --- banner ---
Write-Host ""
Write-Host "################################################################################" -ForegroundColor Red
Write-Host "#     Hardening-Lab . DEHARDENING of an Active Directory domain (lab only)      #" -ForegroundColor Red
Write-Host "#                                                                              #" -ForegroundColor Red
Write-Host "#  This script will WEAKEN the security of THIS DOMAIN on purpose.              #" -ForegroundColor Red
Write-Host "#  Run it ONLY in an isolated lab VM with a fresh snapshot.                     #" -ForegroundColor Red
Write-Host "#  To recover a safe state: restore the snapshot or run it again with -Undo.    #" -ForegroundColor Red
Write-Host "################################################################################" -ForegroundColor Red
Write-Host ""
Write-Host "   Domain: $Fqdn" -ForegroundColor Yellow

if (-not $Force) {
    $ans = Read-Host "Type 'DEHARDEN' to continue"
    if ($ans -ne 'DEHARDEN') { Write-Host "Cancelled."; exit 0 }
}

New-Item -ItemType Directory -Force -Path $BackupDir | Out-Null
Log "=== Dehardening started (Active Directory $Fqdn) $ts ==="
Log "Backups in: $BackupDir"

# Create a user, or reset it if it already exists, so re-runs converge.
function Set-LabUser([string]$Sam, [string]$Pass, [string]$Description) {
    $sec = ConvertTo-SecureString $Pass -AsPlainText -Force
    if (-not (Get-ADUser -Filter "SamAccountName -eq '$Sam'" -ErrorAction SilentlyContinue)) {
        New-ADUser -Name $Sam -SamAccountName $Sam -UserPrincipalName "$Sam@$Fqdn" `
            -Path $UsersOU -AccountPassword $sec -Enabled $true -Description $Description
        OK "user '$Sam' created"
    } else {
        Set-ADAccountPassword -Identity $Sam -Reset -NewPassword $sec
        Set-ADUser -Identity $Sam -Description $Description
        Enable-ADAccount -Identity $Sam
        OK "user '$Sam' already existed -> password reset"
    }
}

#==============================================================================
# 0) Back up the audit policy
#==============================================================================
Step "0) Back up the audit policy"
auditpol /backup /file:"$BackupDir\auditpol-BEFORE.csv" | Out-Null
OK "audit policy exported to $BackupDir\auditpol-BEFORE.csv"

#==============================================================================
# 1) Ordinary users (decoys, long random passwords: NOT crackable)
#==============================================================================
Step "1) Ordinary domain users (decoys)"
foreach ($u in $DecoyUsers) {
    Set-LabUser -Sam $u -Pass (New-RandomPassword 32) -Description 'Staff'
}
OK "decoys: $($DecoyUsers -join ', ') (pre-auth required, random passwords)"

#==============================================================================
# 2) AS-REP roasting: user without Kerberos pre-authentication
#==============================================================================
Step "2) User without Kerberos pre-authentication (AS-REP roasting)"
Set-LabUser -Sam $AsrepUser -Pass $AsrepPass -Description 'Staff'
Set-ADAccountControl -Identity $AsrepUser -DoesNotRequirePreAuth $true
# Allow RC4 explicitly, as many legacy domains still do. Since the 2026 Kerberos
# updates (CVE-2026-20833) a DC assumes AES only when this attribute is empty.
Set-ADUser -Identity $AsrepUser -Replace @{'msDS-SupportedEncryptionTypes' = 0x24}
OK "'$AsrepUser' / '$AsrepPass' with DONT_REQ_PREAUTH: anyone can ask the DC for an AS-REP"

#==============================================================================
# 3) Kerberoasting: user account with an SPN, weak password and RC4
#==============================================================================
Step "3) Service account with SPN, weak password and RC4 (Kerberoasting)"
Set-LabUser -Sam $ServiceUser -Pass $ServicePass -Description 'SQL Server service account'
$spn = "MSSQLSvc/sql01.$($Fqdn):1433"
Set-ADUser -Identity $ServiceUser -ServicePrincipalNames @{Replace = $spn}
Set-ADUser -Identity $ServiceUser -PasswordNeverExpires $true
# 0x24 = RC4 tickets + AES session keys: the per-account RC4 exception that
# Microsoft documents for legacy services. Tickets come back as $krb5tgs$23$.
Set-ADUser -Identity $ServiceUser -Replace @{'msDS-SupportedEncryptionTypes' = 0x24}
OK "'$ServiceUser' / '$ServicePass', SPN $spn, password never expires, RC4 allowed"

#==============================================================================
# 4) Over-privileged service account: member of Domain Admins
#==============================================================================
Step "4) Service account in Domain Admins"
Add-ADGroupMember -Identity $DaSid -Members $ServiceUser -ErrorAction SilentlyContinue
OK "'$ServiceUser' added to Domain Admins (cracking it = owning the domain)"

#==============================================================================
# 5) Kerberos auditing off (no 4768 / 4769)
#==============================================================================
Step "5) Kerberos auditing disabled"
auditpol /set /subcategory:"$AuditKerbAS"  /success:disable /failure:disable | Out-Null
auditpol /set /subcategory:"$AuditKerbTGS" /success:disable /failure:disable | Out-Null
OK "Kerberos Authentication Service (4768) and Service Ticket Operations (4769) not audited"
WarnMsg "a domain GPO that configures advanced auditing will switch this back on at the next refresh."

#==============================================================================
# SUMMARY
#==============================================================================
Step "SUMMARY"
@"

   The domain $Fqdn is now DEHARDENED. Weaknesses introduced:
     1. Decoy users: $($DecoyUsers -join ', ') (safe, for the user list)
     2. '$AsrepUser' / '$AsrepPass' does not require Kerberos pre-authentication
     3. '$ServiceUser' / '$ServicePass' has SPN $spn, RC4 allowed, password never expires
     4. '$ServiceUser' is a member of Domain Admins
     5. Kerberos auditing (4768 / 4769) disabled

   Backups: $BackupDir (auditpol-BEFORE.csv)
   Log:     $Log

   Next: note this DC's IP (ipconfig), run the exploitation demos from the
   attacker box, then re-harden following docs/active-directory.md.
   Undo: restore the snapshot or run .\Deharden-ActiveDirectory.ps1 -Undo
"@ | Tee-Object -FilePath $Log -Append | Write-Host

Log "=== Dehardening finished (Active Directory $Fqdn) ==="
