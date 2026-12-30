#Requires -Version 5.1
<#
.SYNOPSIS
    LAPS_INSTALL - Einrichtung von Windows LAPS im Active Directory (GUI).

.DESCRIPTION
    Prüft, welche Bausteine für Windows LAPS vorhanden sind, und legt die fehlenden an:
      1. Ziel-OU
      2. AD-Schema (Update-LapsADSchema)
      3. Gruppe zum Lesen, Entschlüsseln und Zurücksetzen der Passwörter
      4. Computer-Selbstrechte auf der OU (Set-LapsADComputerSelfPermission)
      5. Leserechte der Gruppe (Set-LapsADReadPasswordPermission)
      6. Reset-Rechte der Gruppe (Set-LapsADResetPasswordPermission)
      7. Gruppenrichtlinie mit den LAPS-Einstellungen
      8. Verknüpfung der Gruppenrichtlinie mit der OU
      9. LAPS-Vorlagen (ADMX/ADML) im zentralen Speicher, falls einer vorhanden ist
    Zusätzlich: Überwachung der Passwortabrufe, Berechtigungen anzeigen, LAPS-Test (ohne Passwortanzeige).

    Voraussetzungen:
      - Windows PowerShell 5.1, am besten als Administrator gestartet
      - Windows LAPS PowerShell-Modul (LAPS) - Windows 10/11 bzw. Server 2019+ mit Update ab April 2023
      - RSAT: ActiveDirectory und Gruppenrichtlinienverwaltung (können aus dem Tool heraus installiert werden)
      - Schema-Erweiterung: Mitglied der Gruppe "Schema-Admins"
      - Alles andere: Domänen-Admin oder gleichwertige Rechte

    Autor: Andreas Hepp | www.phinit.de
    Versionsangaben werden in easyLAPS/README.md und easyLAPS/CHANGELOG.md gepflegt.
#>

# Unter PowerShell 7 (Core) in Windows PowerShell 5.1 neu starten (Windows Forms / LAPS-Modul)
if ($PSVersionTable.PSEdition -eq 'Core' -and -not [string]::IsNullOrWhiteSpace($PSCommandPath)) {
    $winPS = Join-Path $env:SystemRoot "System32\WindowsPowerShell\v1.0\powershell.exe"
    if (Test-Path -Path $winPS) {
        Start-Process -FilePath $winPS -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-STA", "-File", "`"$PSCommandPath`"")
        exit 0
    }
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()
$ProgressPreference = 'SilentlyContinue'

# Attribute, die Update-LapsADSchema anlegt. msLAPS-CurrentPasswordVersion gehört nicht dazu,
# weil es erst mit dem ersten Domänencontroller unter Windows Server 2025 ins Schema kommt.
$script:WindowsLapsSchemaAttributes = @(
    'msLAPS-PasswordExpirationTime', 'msLAPS-Password', 'msLAPS-EncryptedPassword',
    'msLAPS-EncryptedPasswordHistory', 'msLAPS-EncryptedDSRMPassword', 'msLAPS-EncryptedDSRMPasswordHistory'
)
# Eigenschaftensatz ms-LAPS-Encrypted-Password-Attributes
$script:LapsEncryptedPropertySet = [guid]'f3531ec6-6330-4f8e-8d39-7a671fbac605'
$script:LapsPolicyKey = 'HKLM\Software\Microsoft\Windows\CurrentVersion\Policies\LAPS'

#region Hilfsfunktionen
function Write-UiLog {
    param([string]$Message)
    $line = "[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), ($Message -replace '\r?\n', [Environment]::NewLine)
    $txtLog.AppendText($line + [Environment]::NewLine)
    $txtLog.SelectionStart = $txtLog.TextLength
    $txtLog.ScrollToCaret()
    $txtLog.Refresh()
}

function Show-Info {
    param([string]$Text, [string]$Title = "Information")
    [void][System.Windows.Forms.MessageBox]::Show($Text, $Title, [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
}

function Show-ErrorMessage {
    param([string]$Text, [string]$Title = "Fehler")
    [void][System.Windows.Forms.MessageBox]::Show($Text, $Title, [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
}

function Confirm-Action {
    param([string]$Text, [string]$Title = "Bestätigung")
    $answer = [System.Windows.Forms.MessageBox]::Show($Text, $Title, [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning, [System.Windows.Forms.MessageBoxDefaultButton]::Button2)
    return ($answer -eq [System.Windows.Forms.DialogResult]::Yes)
}

function Test-IsElevated {
    $principal = New-Object System.Security.Principal.WindowsPrincipal([System.Security.Principal.WindowsIdentity]::GetCurrent())
    return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
}

# Fehlende RSAT-Module nach Rückfrage installieren (Server: Feature, Client: optionales Windows-Feature)
function Install-RsatModule {
    param([Parameter(Mandatory = $true)][ValidateSet('ActiveDirectory', 'GroupPolicy')][string]$Name)
    if (-not (Test-IsElevated)) {
        Write-UiLog "Modul '$Name' fehlt. Zum Installieren das Tool als Administrator starten."
        return $false
    }
    if (-not (Confirm-Action -Text "Das PowerShell-Modul '$Name' (RSAT) fehlt auf diesem Computer.`n`nJetzt installieren?" -Title "Modul installieren")) { return $false }
    Write-UiLog "Installiere RSAT-Modul '$Name' ..."
    if (Get-Command -Name Install-WindowsFeature -ErrorAction SilentlyContinue) {
        $feature = if ($Name -eq 'GroupPolicy') { 'GPMC' } else { 'RSAT-AD-PowerShell' }
        [void](Install-WindowsFeature -Name $feature -ErrorAction Stop)
    }
    else {
        $capability = if ($Name -eq 'GroupPolicy') { 'Rsat.GroupPolicy.Management.Tools~~~~0.0.1.0' } else { 'Rsat.ActiveDirectory.DS-LDS.Tools~~~~0.0.1.0' }
        [void](Add-WindowsCapability -Online -Name $capability -ErrorAction Stop)
    }
    return $true
}

function Import-RequiredModule {
    param([Parameter(Mandatory = $true)][string[]]$Name)
    foreach ($module in $Name) {
        if (Get-Module -Name $module) { continue }
        if ($module -ne 'LAPS' -and -not (Get-Module -Name $module -ListAvailable)) { [void](Install-RsatModule -Name $module) }
        try { Import-Module $module -ErrorAction Stop -WarningAction SilentlyContinue }
        catch {
            $hint = if ($module -eq 'LAPS') { "Es ist Teil von Windows ab dem Update vom April 2023 (Windows 10/11, Server 2019 und neuer). Bitte Windows-Updates installieren." }
                    else { "Es gehört zu den Remoteserver-Verwaltungstools (RSAT)." }
            throw "Das PowerShell-Modul '$module' ist nicht verfügbar. $hint`n$($_.Exception.Message)"
        }
    }
}

# Ermittelt die OU (bzw. den Container) des lokalen Computers
function Get-LocalComputerOU {
    $computer = Get-ADComputer -Identity $env:COMPUTERNAME -ErrorAction Stop
    return (Get-ParentDN -DistinguishedName ([string]$computer.DistinguishedName))
}

function Get-ParentDN {
    param([Parameter(Mandatory = $true)][string]$DistinguishedName)
    $parts = [regex]::Split($DistinguishedName, '(?<!\\),')
    if ($parts.Length -lt 2) { throw "DistinguishedName '$DistinguishedName' konnte nicht ausgewertet werden." }
    return $DistinguishedName.Substring($parts[0].Length + 1).Trim()
}

function ConvertTo-LdapFilterValue {
    param([Parameter(Mandatory = $true)][string]$Value)
    return $Value.Replace('\', '\5c').Replace('*', '\2a').Replace('(', '\28').Replace(')', '\29').Replace([string][char]0, '\00')
}

# LAPS-Cmdlets auf denselben Domänencontroller lenken wie alle anderen Schritte. Neue Objekte wären sonst
# auf einem anderen Domänencontroller noch nicht vorhanden.
function Get-LapsServerParam {
    param([Parameter(Mandatory = $true)][string]$Command, [Parameter(Mandatory = $true)][hashtable]$Context)
    $available = (Get-Command -Name $Command -ErrorAction Stop).Parameters
    if ($available.ContainsKey('DomainController')) { return @{ DomainController = $Context.Server } }
    if ($available.ContainsKey('Domain')) { return @{ Domain = $Context.Domain } }
    return @{}
}

function Invoke-WithWaitCursor {
    param([Parameter(Mandatory = $true)][scriptblock]$ScriptBlock)
    $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    try { & $ScriptBlock }
    finally { $form.Cursor = [System.Windows.Forms.Cursors]::Default }
}

# Rahmen für alle Schaltflächen: Sanduhr, Protokoll und Fehlermeldung an einer Stelle
function Invoke-UiAction {
    param([Parameter(Mandatory = $true)][string]$Name, [Parameter(Mandatory = $true)][scriptblock]$ScriptBlock)
    try { Invoke-WithWaitCursor $ScriptBlock }
    catch {
        Write-UiLog "$Name`: FEHLER - $($_.Exception.Message)"
        Show-ErrorMessage "$Name`:`n`n$($_.Exception.Message)"
    }
}
#endregion

#region Kontext und Status
# Liest die Eingaben und ermittelt Domäne, Domänencontroller, OU und Gruppe
function Get-SetupContext {
    param([switch]$RequireOU)
    Import-RequiredModule -Name ActiveDirectory

    $ou = $txtOU.Text.Trim()
    if ([string]::IsNullOrWhiteSpace($ou)) { throw "Bitte den DistinguishedName der Ziel-OU eingeben (z. B. OU=Clients,DC=contoso,DC=local)." }
    $domainParts = @([regex]::Split($ou, '(?<!\\),') | Where-Object { $_ -match '^\s*DC=' } | ForEach-Object { ($_ -replace '^\s*DC=', '').Trim() })
    if ($domainParts.Count -eq 0) { throw "'$ou' ist kein gültiger DistinguishedName (Beispiel: OU=Clients,DC=contoso,DC=local)." }

    $domainName = $domainParts -join '.'
    $domain = Get-ADDomain -Identity $domainName -Server $domainName -ErrorAction Stop
    $server = [string]$domain.PDCEmulator
    $level = (Get-ADObject -Identity $domain.DistinguishedName -Server $server -Properties 'msDS-Behavior-Version' -ErrorAction Stop).'msDS-Behavior-Version'

    $context = @{
        OU = $ou; OUExists = $false; OUClass = ''
        Domain = [string]$domain.DNSRoot; DomainDN = [string]$domain.DistinguishedName; NetBIOS = [string]$domain.NetBIOSName; Server = $server
        SupportsEncryption = ([int]$level -ge 7)   # 7 = Domänenfunktionsebene Windows Server 2016
        IsDomainControllers = $false
        Group = $txtGroup.Text.Trim(); GroupSid = $null; GroupCreatable = $false
        GpoName = $txtGpo.Text.Trim()
    }

    $escapedOU = ConvertTo-LdapFilterValue -Value $ou
    $target = Get-ADObject -LDAPFilter "(distinguishedName=$escapedOU)" -SearchBase $context.DomainDN -Server $server -ErrorAction Stop | Select-Object -First 1
    if ($target) {
        $context.OU = [string]$target.DistinguishedName
        $context.OUExists = $true
        $context.OUClass = [string]$target.ObjectClass
        $context.IsDomainControllers = $context.OU -eq [string]$domain.DomainControllersContainer
    }
    elseif ($RequireOU) { throw "Die OU '$ou' ist in der Domäne $domainName nicht vorhanden. Über 'Fehlendes anlegen' kann sie erstellt werden." }

    if ($context.Group) { Resolve-SetupGroup -Context $context }
    return $context
}

function Resolve-SetupGroup {
    param([Parameter(Mandatory = $true)][hashtable]$Context)
    $name = $Context.Group
    $prefix = ''
    if ($name -match '^([^\\]+)\\(.+)$') { $prefix = $Matches[1]; $name = $Matches[2] }

    if ($name -notmatch '@' -and ($prefix -eq '' -or $prefix -eq $Context.NetBIOS -or $prefix -eq $Context.Domain)) {
        $filter = "(&(|(objectClass=group)(objectCategory=person))(sAMAccountName=$(ConvertTo-LdapFilterValue -Value $name)))"
        $found = Get-ADObject -LDAPFilter $filter -SearchBase $Context.DomainDN -Server $Context.Server -Properties objectSid -ErrorAction Stop | Select-Object -First 1
        $Context.Group = "$($Context.NetBIOS)\$name"
        $Context.GroupCreatable = $true
        if ($found) { $Context.GroupSid = [string]$found.objectSid }
        return
    }
    try {
        # Gruppe aus einer anderen Domäne oder Angabe als name@domäne
        $Context.GroupSid = (New-Object System.Security.Principal.NTAccount($Context.Group)).Translate([System.Security.Principal.SecurityIdentifier]).Value
    }
    catch { $Context.GroupSid = $null }
}

# Fehlende Schemaattribute bzw. Attribute, die der Klasse computer nicht zugeordnet sind
function Get-MissingLapsSchemaAttribute {
    param([Parameter(Mandatory = $true)][hashtable]$Context)
    $schemaDN = [string](Get-ADRootDSE -Server $Context.Server -ErrorAction Stop).schemaNamingContext
    $ldapFilter = '(|' + (($script:WindowsLapsSchemaAttributes | ForEach-Object { "(lDAPDisplayName=$_)" }) -join '') + ')'
    $Context.SchemaGuid = @{}
    foreach ($attribute in @(Get-ADObject -SearchBase $schemaDN -LDAPFilter $ldapFilter -Properties lDAPDisplayName, schemaIDGUID -Server $Context.Server -ErrorAction Stop)) {
        $Context.SchemaGuid[[string]$attribute.lDAPDisplayName] = New-Object System.Guid (, [byte[]]$attribute.schemaIDGUID)
    }
    $class = Get-ADObject -SearchBase $schemaDN -LDAPFilter '(&(objectClass=classSchema)(lDAPDisplayName=computer))' -Properties mayContain -Server $Context.Server -ErrorAction Stop | Select-Object -First 1
    $linked = @($class.mayContain | ForEach-Object { [string]$_ })
    return @($script:WindowsLapsSchemaAttributes | Where-Object { -not $Context.SchemaGuid.ContainsKey($_) -or $linked -notcontains $_ })
}

# Prüft in der Zugriffsliste der OU, ob ein Konto die Rechte für die LAPS-Attribute besitzt
function Test-LapsPermission {
    param([Parameter(Mandatory = $true)][hashtable]$Context, [Parameter(Mandatory = $true)][string]$Sid, [Parameter(Mandatory = $true)][ValidateSet('Self', 'Read', 'Reset')][string]$Type)
    if (-not $Context.OUExists -or -not $Context.SchemaGuid -or $Context.SchemaGuid.Count -eq 0) { return $false }
    if ($null -eq $Context.AccessRules) {
        $object = Get-ADObject -Identity $Context.OU -Properties nTSecurityDescriptor -Server $Context.Server -ErrorAction Stop
        $Context.AccessRules = @($object.nTSecurityDescriptor.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))
    }
    $guids = if ($Type -eq 'Read') { @($Context.SchemaGuid['msLAPS-Password'], $Context.SchemaGuid['msLAPS-EncryptedPassword'], $script:LapsEncryptedPropertySet) }
             elseif ($Type -eq 'Reset') { @($Context.SchemaGuid['msLAPS-PasswordExpirationTime']) }
             else { @($Context.SchemaGuid['msLAPS-Password']) }
    $right = if ($Type -eq 'Read') { [System.DirectoryServices.ActiveDirectoryRights]::ExtendedRight } else { [System.DirectoryServices.ActiveDirectoryRights]::WriteProperty }
    foreach ($rule in $Context.AccessRules) {
        if ([string]$rule.IdentityReference.Value -ne $Sid -or [string]$rule.AccessControlType -ne 'Allow') { continue }
        if (($rule.ActiveDirectoryRights -band $right) -eq $right -and $guids -contains $rule.ObjectType) { return $true }
    }
    return $false
}

# Gewünschte Richtlinienwerte aus der Oberfläche (Bedeutung: MS Learn, laps-management-policy-settings).
# $null = Wert nicht setzen und einen vorhandenen entfernen.
function Get-DesiredPolicy {
    param([Parameter(Mandatory = $true)][hashtable]$Context)
    $account = $txtAccount.Text.Trim()
    $encrypt = $chkEncrypt.Checked -and $Context.SupportsEncryption
    $auto = $chkAutoAccount.Checked
    return [ordered]@{
        BackupDirectory                         = 2     # Active Directory
        PasswordComplexity                      = 4     # Groß-/Kleinbuchstaben, Zahlen, Sonderzeichen
        PasswordLength                          = [int]$numLength.Value
        PasswordAgeDays                         = [int]$numAge.Value
        PasswordExpirationProtectionEnabled     = 1
        ADPasswordEncryptionEnabled             = [int]$encrypt
        ADPasswordEncryptionPrincipal           = $(if ($encrypt -and $Context.GroupSid) { [string]$Context.GroupSid } else { $null })
        ADEncryptedPasswordHistorySize          = $(if ($encrypt) { [int]$numHistory.Value } else { $null })
        ADBackupDSRMPassword                    = $(if ($Context.IsDomainControllers -and $encrypt) { 1 } else { $null })
        AdministratorAccountName                = $(if ($account -and -not $auto) { $account } else { $null })
        AutomaticAccountManagementEnabled       = $(if ($auto) { 1 } else { $null })
        AutomaticAccountManagementTarget        = $(if ($auto) { 1 } else { $null })
        AutomaticAccountManagementEnableAccount = $(if ($auto) { 1 } else { $null })
        AutomaticAccountManagementNameOrPrefix  = $(if ($auto -and $account) { $account } else { $null })
    }
}

# Vorhandene LAPS-Werte einer Gruppenrichtlinie (leer, wenn der Schlüssel dort nicht vorkommt)
function Get-GpoLapsValue {
    param([Parameter(Mandatory = $true)][guid]$Id, [Parameter(Mandatory = $true)][hashtable]$Context)
    $values = @{}
    foreach ($entry in @(Get-GPRegistryValue -Guid $Id -Key $script:LapsPolicyKey -Domain $Context.Domain -Server $Context.Server -ErrorAction SilentlyContinue)) {
        if ([string]::IsNullOrEmpty([string]$entry.ValueName)) { continue }
        # Zeichenketten kommen mit angehängtem Nullzeichen zurück
        $values[[string]$entry.ValueName] = if ($entry.Value -is [string]) { $entry.Value.TrimEnd([char]0) } else { $entry.Value }
    }
    return $values
}

function Get-PolicyDifference {
    param([hashtable]$Current, [System.Collections.IDictionary]$Desired)
    foreach ($name in $Desired.Keys) {
        $old = if ($Current.ContainsKey($name)) { [string]$Current[$name] } else { '' }
        $new = [string]$Desired[$name]
        if ($old -ne $new) { [PSCustomObject]@{ Name = $name; Old = $old; New = $Desired[$name] } }
    }
}

function Get-SetupGpo {
    param([Parameter(Mandatory = $true)][hashtable]$Context)
    # Get-GPO -Name meldet eine fehlende Richtlinie als Fehler, der sich nicht von anderen Fehlern unterscheiden lässt
    return (Get-GPO -All -Domain $Context.Domain -Server $Context.Server -ErrorAction Stop | Where-Object { $_.DisplayName -eq $Context.GpoName } | Select-Object -First 1)
}

function Get-CentralStoreStatus {
    param([Parameter(Mandatory = $true)][hashtable]$Context)
    $store = "\\$($Context.Server)\SYSVOL\$($Context.Domain)\Policies\PolicyDefinitions"
    $local = Join-Path $env:SystemRoot 'PolicyDefinitions'
    return @{
        Store = $store; Local = $local
        Exists = (Test-Path -LiteralPath $store)
        HasTemplate = (Test-Path -LiteralPath (Join-Path $store 'LAPS.admx'))
        LocalTemplate = (Test-Path -LiteralPath (Join-Path $local 'LAPS.admx'))
    }
}

# Status aller Bausteine. State: OK, Fehlt, Hinweis (nichts zu tun, aber wichtig), Blockiert (erst nach einem anderen Schritt prüfbar)
function Get-SetupStatus {
    param([Parameter(Mandatory = $true)][hashtable]$Context)
    $items = New-Object System.Collections.Generic.List[object]
    $add = { param($Key, $Name, $State, $Detail) $items.Add([PSCustomObject]@{ Key = $Key; Name = $Name; State = $State; Detail = $Detail }) }

    if ($Context.OUExists) { & $add 'OU' 'Ziel-OU' 'OK' $Context.OU } else { & $add 'OU' 'Ziel-OU' 'Fehlt' "$($Context.OU) wird angelegt" }

    $missing = @(Get-MissingLapsSchemaAttribute -Context $Context)
    if ($missing.Count -eq 0) { & $add 'Schema' 'AD-Schema' 'OK' 'Alle Windows-LAPS-Attribute vorhanden' } else { & $add 'Schema' 'AD-Schema' 'Fehlt' ($missing -join ', ') }

    if (-not $Context.Group) { & $add 'Group' 'Gruppe' 'Hinweis' 'Keine angegeben - nur Domänen-Admins können Passwörter lesen' }
    elseif ($Context.GroupSid) { & $add 'Group' 'Gruppe' 'OK' $Context.Group }
    elseif ($Context.GroupCreatable) { & $add 'Group' 'Gruppe' 'Fehlt' "$($Context.Group) wird angelegt" }
    else { & $add 'Group' 'Gruppe' 'Fehler' "$($Context.Group) nicht gefunden (Anlegen nur in der Domäne der OU möglich)" }

    $aclReady = $Context.OUExists -and $missing.Count -eq 0
    if (-not $aclReady) { & $add 'Self' 'Computer-Selbstrechte' 'Fehlt' 'Wird nach OU und Schema gesetzt' }
    elseif (Test-LapsPermission -Context $Context -Sid 'S-1-5-10' -Type Self) { & $add 'Self' 'Computer-Selbstrechte' 'OK' 'Computer dürfen ihr Passwort speichern' }
    else { & $add 'Self' 'Computer-Selbstrechte' 'Fehlt' 'Computer können ihr Passwort nicht speichern' }

    foreach ($type in 'Read', 'Reset') {
        if (-not $Context.Group) { continue }
        $label = if ($type -eq 'Read') { 'Leserechte der Gruppe' } else { 'Reset-Rechte der Gruppe' }
        if ($aclReady -and $Context.GroupSid -and (Test-LapsPermission -Context $Context -Sid $Context.GroupSid -Type $type)) { & $add $type $label 'OK' $Context.Group }
        else { & $add $type $label 'Fehlt' $Context.Group }
    }

    if ($Context.OUExists -and $Context.OUClass -notin @('organizationalUnit', 'domainDNS')) {
        & $add 'Gpo' 'Gruppenrichtlinie' 'Fehler' 'Mit einem Container (z. B. CN=Computers) lässt sich keine Richtlinie verknüpfen. Bitte eine OU angeben.'
    }
    else {
        $gpo = Get-SetupGpo -Context $Context
        $Context.Gpo = $gpo
        if ($gpo) {
            $difference = @(Get-PolicyDifference -Current (Get-GpoLapsValue -Id $gpo.Id -Context $Context) -Desired (Get-DesiredPolicy -Context $Context))
            if ([string]$gpo.GpoStatus -in @('AllSettingsDisabled', 'ComputerSettingsDisabled')) { & $add 'GpoState' 'Status der Richtlinie' 'Hinweis' "Computereinstellungen sind in '$($gpo.DisplayName)' deaktiviert - LAPS wird nicht angewendet" }
            if ($Context.Group -and -not $Context.GroupSid) { & $add 'Gpo' 'Gruppenrichtlinie' 'Fehlt' "'$($gpo.DisplayName)' wird nach dem Anlegen der Gruppe angepasst" }
            elseif ($difference.Count -eq 0) { & $add 'Gpo' 'Gruppenrichtlinie' 'OK' "'$($gpo.DisplayName)' enthält die gewünschten Werte" }
            else { & $add 'Gpo' 'Gruppenrichtlinie' 'Fehlt' ("Änderungen: " + (@($difference | ForEach-Object { "$($_.Name): $(if ($_.Old) { $_.Old } else { '-' }) -> $(if ($null -ne $_.New) { $_.New } else { 'entfernen' })" }) -join '; ')) }
        }
        else { & $add 'Gpo' 'Gruppenrichtlinie' 'Fehlt' "'$($Context.GpoName)' wird angelegt" }

        if ($Context.OUExists) {
            $inheritance = Get-GPInheritance -Target $Context.OU -Domain $Context.Domain -Server $Context.Server -ErrorAction Stop
            $link = if ($gpo) { @($inheritance.GpoLinks | Where-Object { [guid]$_.GpoId -eq [guid]$gpo.Id }) | Select-Object -First 1 }
            if ($link -and $link.Enabled) { & $add 'Link' 'Verknüpfung mit der OU' 'OK' 'Aktiv' }
            else { & $add 'Link' 'Verknüpfung mit der OU' 'Fehlt' $(if ($link) { 'Vorhanden, aber deaktiviert' } else { 'Noch nicht verknüpft' }) }

            # Andere Richtlinien mit LAPS-Einstellungen auf derselben OU können sich gegenseitig überschreiben
            foreach ($other in @($inheritance.InheritedGpoLinks | Where-Object { $_.Enabled -and (-not $gpo -or [guid]$_.GpoId -ne [guid]$gpo.Id) })) {
                if ((Get-GpoLapsValue -Id $other.GpoId -Context $Context).Count -gt 0) { & $add 'Conflict' 'Weitere LAPS-Richtlinie' 'Hinweis' "'$($other.DisplayName)' enthält ebenfalls LAPS-Einstellungen für diese OU" }
            }
        }
        else { & $add 'Link' 'Verknüpfung mit der OU' 'Fehlt' 'Wird nach dem Anlegen der OU gesetzt' }
    }

    $store = Get-CentralStoreStatus -Context $Context
    if (-not $store.Exists) { & $add 'Store' 'LAPS-Vorlagen' 'OK' 'Kein zentraler Speicher - es gelten die lokalen Vorlagen' }
    elseif ($store.HasTemplate) { & $add 'Store' 'LAPS-Vorlagen' 'OK' 'LAPS.admx liegt im zentralen Speicher' }
    elseif ($store.LocalTemplate) { & $add 'Store' 'LAPS-Vorlagen' 'Fehlt' 'LAPS.admx fehlt im zentralen Speicher und wird kopiert' }
    else { & $add 'Store' 'LAPS-Vorlagen' 'Hinweis' 'LAPS.admx fehlt im zentralen Speicher und auch auf diesem Computer' }

    if ($chkEncrypt.Checked -and -not $Context.SupportsEncryption) { & $add 'Encryption' 'Verschlüsselung' 'Hinweis' 'Domänenfunktionsebene ist niedriger als 2016 - Passwörter werden unverschlüsselt gespeichert und nur über Rechte geschützt' }
    if ($Context.IsDomainControllers -and $Context.SupportsEncryption -and $chkEncrypt.Checked) { & $add 'Dsrm' 'Domänencontroller' 'Hinweis' 'Es wird das DSRM-Passwort gesichert. Entschlüsseln können es nur Domänen-Admins.' }
    return $items.ToArray()
}
#endregion

#region Einrichtungsschritte (werfen bei Fehlern eine Ausnahme)
function New-SetupOU {
    param([Parameter(Mandatory = $true)][hashtable]$Context)
    $first = [regex]::Split($Context.OU, '(?<!\\),')[0].Trim()
    if ($first -notmatch '^OU=(.+)$') { throw "Es können nur OUs angelegt werden: '$($Context.OU)' muss mit 'OU=' beginnen." }
    $name = $Matches[1] -replace '\\(.)', '$1'
    New-ADOrganizationalUnit -Name $name -Path (Get-ParentDN -DistinguishedName $Context.OU) -ProtectedFromAccidentalDeletion $true -Server $Context.Server -ErrorAction Stop
    $Context.OUExists = $true
    $Context.OUClass = 'organizationalUnit'
}

function Update-SetupSchema {
    param([Parameter(Mandatory = $true)][hashtable]$Context)
    $parameters = @{ Verbose = $true; ErrorAction = 'Stop' }
    if ((Get-Command -Name Update-LapsADSchema -ErrorAction Stop).Parameters.ContainsKey('Confirm')) { $parameters.Confirm = $false }
    $output = Update-LapsADSchema @parameters 4>&1 | Out-String
    if ($output.Trim()) { Write-UiLog $output.Trim() }

    # Das Schema wird auf dem Schemamaster geändert und muss erst zum verwendeten Domänencontroller repliziert werden
    for ($try = 1; $try -le 12; $try++) {
        if (@(Get-MissingLapsSchemaAttribute -Context $Context).Count -eq 0) { return }
        Write-UiLog "Warte auf die Replikation des Schemas zu $($Context.Server) ($try/12) ..."
        Start-Sleep -Seconds 5
    }
    throw "Das Schema wurde erweitert, ist auf $($Context.Server) aber noch nicht angekommen. Bitte die Replikation abwarten und danach erneut 'Fehlendes anlegen' ausführen."
}

function New-SetupGroup {
    param([Parameter(Mandatory = $true)][hashtable]$Context)
    $name = $Context.Group.Substring($Context.Group.IndexOf('\') + 1)
    $group = New-ADGroup -Name $name -SamAccountName $name -GroupScope Global -GroupCategory Security -Description 'Darf Windows-LAPS-Passwörter lesen, entschlüsseln und zurücksetzen' -Server $Context.Server -PassThru -ErrorAction Stop
    $Context.GroupSid = [string]$group.SID
}

function Set-SetupPermission {
    param([Parameter(Mandatory = $true)][hashtable]$Context, [Parameter(Mandatory = $true)][ValidateSet('Self', 'Read', 'Reset')][string]$Type)
    $command = @{ Self = 'Set-LapsADComputerSelfPermission'; Read = 'Set-LapsADReadPasswordPermission'; Reset = 'Set-LapsADResetPasswordPermission' }[$Type]
    $parameters = Get-LapsServerParam -Command $command -Context $Context
    if ($Type -ne 'Self') {
        if (-not $Context.GroupSid) { throw "Die Gruppe '$($Context.Group)' wurde nicht gefunden." }
        # SID statt Name: funktioniert auch bei einer gerade erst angelegten Gruppe
        $parameters.AllowedPrincipals = @($Context.GroupSid)
    }
    $output = & $command -Identity $Context.OU @parameters -ErrorAction Stop | Out-String
    if ($output.Trim()) { Write-UiLog $output.Trim() }
    $Context.AccessRules = $null
}

function Set-SetupGpo {
    param([Parameter(Mandatory = $true)][hashtable]$Context)
    if (-not $Context.GpoName) { throw "Bitte einen Namen für die Gruppenrichtlinie angeben." }
    if ($Context.Group -and -not $Context.GroupSid) { throw "Die Gruppe '$($Context.Group)' fehlt. Ohne sie könnten nur Domänen-Admins die Passwörter entschlüsseln." }
    $common = @{ Domain = $Context.Domain; Server = $Context.Server; ErrorAction = 'Stop' }
    $gpo = Get-SetupGpo -Context $Context
    if (-not $gpo) {
        $gpo = New-GPO -Name $Context.GpoName -Comment 'Windows LAPS: lokales Administratorkonto verwalten (erstellt mit LAPS_INSTALL)' @common
        Write-UiLog "Gruppenrichtlinie '$($gpo.DisplayName)' angelegt."
    }
    $Context.Gpo = $gpo
    foreach ($change in @(Get-PolicyDifference -Current (Get-GpoLapsValue -Id $gpo.Id -Context $Context) -Desired (Get-DesiredPolicy -Context $Context))) {
        if ($null -eq $change.New) { [void](Remove-GPRegistryValue -Guid $gpo.Id -Key $script:LapsPolicyKey -ValueName $change.Name @common) }
        else {
            $type = if ($change.New -is [string]) { 'String' } else { 'DWord' }
            [void](Set-GPRegistryValue -Guid $gpo.Id -Key $script:LapsPolicyKey -ValueName $change.Name -Type $type -Value $change.New @common)
        }
        Write-UiLog "Richtlinie: $($change.Name) = $(if ($null -ne $change.New) { $change.New } else { '(entfernt)' })"
    }
}

function Set-SetupGpoLink {
    param([Parameter(Mandatory = $true)][hashtable]$Context)
    if (-not $Context.Gpo) { throw "Die Gruppenrichtlinie '$($Context.GpoName)' ist nicht vorhanden." }
    $common = @{ Domain = $Context.Domain; Server = $Context.Server; ErrorAction = 'Stop' }
    $links = @((Get-GPInheritance -Target $Context.OU @common).GpoLinks | Where-Object { [guid]$_.GpoId -eq [guid]$Context.Gpo.Id })
    if ($links.Count -eq 0) { [void](New-GPLink -Guid $Context.Gpo.Id -Target $Context.OU -LinkEnabled Yes @common) }
    elseif (-not $links[0].Enabled) { [void](Set-GPLink -Guid $Context.Gpo.Id -Target $Context.OU -LinkEnabled Yes @common) }
}

function Copy-SetupTemplate {
    param([Parameter(Mandatory = $true)][hashtable]$Context)
    $store = Get-CentralStoreStatus -Context $Context
    if (-not $store.Exists -or $store.HasTemplate) { return }
    Copy-Item -LiteralPath (Join-Path $store.Local 'LAPS.admx') -Destination $store.Store -ErrorAction Stop
    foreach ($language in @(Get-ChildItem -LiteralPath $store.Local -Directory -ErrorAction Stop)) {
        $file = Join-Path $language.FullName 'LAPS.adml'
        if (-not (Test-Path -LiteralPath $file)) { continue }
        $target = Join-Path $store.Store $language.Name
        if (-not (Test-Path -LiteralPath $target)) { [void](New-Item -Path $target -ItemType Directory -ErrorAction Stop) }
        Copy-Item -LiteralPath $file -Destination $target -ErrorAction Stop
    }
}
#endregion

#region Aktionen der Schaltflächen
function Show-SetupStatus {
    param([object[]]$Items)
    $colors = @{ OK = [System.Drawing.Color]::DarkGreen; Fehlt = [System.Drawing.Color]::Firebrick; Fehler = [System.Drawing.Color]::Firebrick; Hinweis = [System.Drawing.Color]::DarkOrange }
    $lstStatus.Items.Clear()
    foreach ($item in $Items) {
        $row = New-Object System.Windows.Forms.ListViewItem($item.Name)
        [void]$row.SubItems.Add($item.State)
        [void]$row.SubItems.Add($item.Detail)
        $row.ForeColor = $colors[$item.State]
        $row.ToolTipText = $item.Detail
        [void]$lstStatus.Items.Add($row)
    }
    $lstStatus.Refresh()
}

function Get-CheckedStatus {
    param([Parameter(Mandatory = $true)][hashtable]$Context)
    Import-RequiredModule -Name LAPS, GroupPolicy
    if (-not $Context.GpoName) { throw "Bitte einen Namen für die Gruppenrichtlinie angeben." }
    $items = @(Get-SetupStatus -Context $Context)
    Show-SetupStatus -Items $items
    foreach ($item in $items) { Write-UiLog "$($item.Name): $($item.State) - $($item.Detail)" }
    return $items
}

# Legt alle fehlenden Bausteine in der richtigen Reihenfolge an. Bereits Vorhandenes bleibt unverändert.
function Invoke-CompleteSetup {
    $context = Get-SetupContext
    $items = @(Get-CheckedStatus -Context $context)
    $blocking = @($items | Where-Object { $_.State -eq 'Fehler' })
    if ($blocking.Count -gt 0) { throw (@($blocking | ForEach-Object { "$($_.Name): $($_.Detail)" }) -join "`n") }

    $open = @($items | Where-Object { $_.State -eq 'Fehlt' })
    if ($open.Count -eq 0) {
        Show-Info "Windows LAPS ist für diese OU vollständig eingerichtet. Es fehlt nichts."
        return
    }
    $question = "Folgendes wird in der Domäne $($context.Domain) angelegt oder geändert:`n`n" + (@($open | ForEach-Object { "- $($_.Name): $($_.Detail)" }) -join "`n")
    if ($open.Key -contains 'Schema') {
        $question += "`n`nACHTUNG: Die Schema-Erweiterung gilt für die gesamte Gesamtstruktur und kann NICHT rückgängig gemacht werden. Erforderlich ist die Mitgliedschaft in 'Schema-Admins'."
    }
    if (-not (Confirm-Action -Text ($question + "`n`nFortfahren?") -Title "Windows LAPS einrichten")) { Write-UiLog "Einrichtung abgebrochen."; return }

    $steps = [ordered]@{
        OU     = { New-SetupOU -Context $context }
        Schema = { Update-SetupSchema -Context $context }
        Group  = { New-SetupGroup -Context $context }
        Self   = { Set-SetupPermission -Context $context -Type Self }
        Read   = { Set-SetupPermission -Context $context -Type Read }
        Reset  = { Set-SetupPermission -Context $context -Type Reset }
        Gpo    = { Set-SetupGpo -Context $context }
        Link   = { Set-SetupGpoLink -Context $context }
        Store  = { Copy-SetupTemplate -Context $context }
    }
    foreach ($key in $steps.Keys) {
        $item = $open | Where-Object { $_.Key -eq $key } | Select-Object -First 1
        if (-not $item) { continue }
        Write-UiLog "$($item.Name) ..."
        try { & $steps[$key] }
        catch {
            # Die Vorlagen sind für die Funktion nicht nötig. Alle anderen Schritte bauen aufeinander auf.
            if ($key -ne 'Store') { throw "Schritt '$($item.Name)' ist fehlgeschlagen. Die folgenden Schritte wurden nicht ausgeführt.`n`n$($_.Exception.Message)" }
            Write-UiLog "LAPS-Vorlagen konnten nicht kopiert werden: $($_.Exception.Message)"
        }
    }

    Write-UiLog "Kontrolle nach der Einrichtung:"
    $context.AccessRules = $null
    $rest = @(Get-CheckedStatus -Context $context | Where-Object { $_.State -eq 'Fehlt' })
    if ($rest.Count -gt 0) {
        Show-ErrorMessage ("Die Einrichtung ist durchgelaufen, die Kontrolle findet aber noch offene Punkte:`n`n" + (@($rest | ForEach-Object { "- $($_.Name): $($_.Detail)" }) -join "`n")) "Kontrolle"
        return
    }
    $next = "Windows LAPS ist eingerichtet.`n`nNächste Schritte:`n"
    if ($context.Group) { $next += "- Berechtigte Personen in die Gruppe '$($context.Group)' aufnehmen (danach neu anmelden).`n" }
    $next += "- Auf einem Gerät der OU 'gpupdate /force' und danach 'Invoke-LapsPolicyProcessing' ausführen. Sonst dauert es bis zu zwei Stunden.`n" +
             "- Anschließend hier 'LAPS testen'."
    if (-not $chkAutoAccount.Checked) { $next += "`n`nHinweis: LAPS verwaltet nur das Passwort. Das lokale Konto muss vorhanden und aktiviert sein; auf Windows-Clients ist der integrierte Administrator normalerweise deaktiviert." }
    Show-Info $next "Fertig"
}

# Einzelner Schritt mit Rückfrage
function Invoke-SingleStep {
    param([Parameter(Mandatory = $true)][string]$Label, [Parameter(Mandatory = $true)][scriptblock]$Step, [switch]$NeedsGroup, [string[]]$Module = @('LAPS'))
    $context = Get-SetupContext -RequireOU
    Import-RequiredModule -Name $Module
    if ($NeedsGroup -and -not $context.GroupSid) { throw "Die Gruppe '$($context.Group)' wurde nicht gefunden.$(if ($context.GroupCreatable) { " Über 'Fehlendes anlegen' kann sie erstellt werden." })" }
    $target = if ($NeedsGroup) { "Gruppe: $($context.Group)`nOU: $($context.OU)" } else { "OU: $($context.OU)" }
    if (-not (Confirm-Action -Text "$Label`n`n$target`n`nFortfahren?")) { return }
    & $Step
    Write-UiLog "$Label`: erledigt ($($context.OU))"
    Show-Info "$Label`n`n$target`n`nErledigt." "Erfolg"
}

# Protokolliert Passwortabrufe als Ereignis 4662 im Sicherheitsprotokoll der Domänencontroller
function Set-LapsAuditing {
    param([Parameter(Mandatory = $true)][hashtable]$Context)
    if (-not (Get-Command -Name Set-LapsADAuditing -ErrorAction SilentlyContinue)) { throw "Set-LapsADAuditing ist in der installierten Version des LAPS-Moduls nicht vorhanden." }
    # S-1-1-0 = Jeder/Everyone, unabhängig von der Sprache des Systems
    $parameters = Get-LapsServerParam -Command Set-LapsADAuditing -Context $Context
    $output = Set-LapsADAuditing -Identity $Context.OU -AuditedPrincipals 'S-1-1-0' -AuditType 'Success, Failure' @parameters -ErrorAction Stop | Out-String
    if ($output.Trim()) { Write-UiLog $output.Trim() }
    Write-UiLog "Zusätzlich muss auf den Domänencontrollern die Überwachungsrichtlinie 'Verzeichnisdienstzugriff' aktiv sein (Ereignis 4662)."
}

function Show-LapsPermission {
    $context = Get-SetupContext -RequireOU
    Import-RequiredModule -Name LAPS
    $parameters = Get-LapsServerParam -Command Find-LapsADExtendedRights -Context $context
    $lines = @(Find-LapsADExtendedRights -Identity $context.OU @parameters -ErrorAction Stop | ForEach-Object { "$($_.ObjectDN)$([Environment]::NewLine)    $(@($_.ExtendedRightHolders) -join ', ')" })
    Write-UiLog ("Konten, die LAPS-Passwörter lesen dürfen:" + [Environment]::NewLine + $(if ($lines.Count) { $lines -join [Environment]::NewLine } else { 'keine gefunden' }))
}

# Testet den Abruf, ohne das Passwort anzuzeigen
function Test-LapsForComputer {
    $computerName = $txtComputer.Text.Trim()
    if ([string]::IsNullOrWhiteSpace($computerName)) { throw "Bitte einen Computernamen eingeben." }
    Import-RequiredModule -Name LAPS
    $info = Get-LapsADPassword -Identity $computerName -AsPlainText -ErrorAction Stop -WarningAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $info) {
        Write-UiLog "Test $computerName`: Keine LAPS-Daten im AD gefunden."
        Show-Info "Für '$computerName' wurden keine LAPS-Daten im AD gefunden.`n`nMögliche Ursachen: Das Gerät liegt nicht in der OU, die Richtlinie wurde noch nicht angewendet oder das Gerät ist nicht aktuell (Update ab April 2023)." "LAPS-Test"
        return
    }
    $length = ([string]$info.Password).Length
    $lines = @(
        "Computer: $($info.ComputerName)",
        "Konto: $($info.Account)",
        "Quelle: $($info.Source)",
        "Entschlüsselung: $($info.DecryptionStatus)",
        "Entschlüsseln darf: $($info.AuthorizedDecryptor)",
        "Passwort lesbar: $(if ($length -gt 0) { "Ja ($length Zeichen)" } else { 'Nein' })",
        "Zuletzt gesetzt: $($info.PasswordUpdateTime)",
        "Läuft ab: $($info.ExpirationTimestamp)"
    )
    $info = $null
    Write-UiLog ("Test:" + [Environment]::NewLine + ($lines -join [Environment]::NewLine))
    Show-Info (($lines -join "`n") + "`n`nDas Passwort selbst wird hier nicht angezeigt (easyLAPS verwenden).") "LAPS-Test"
}
#endregion

#region GUI
$buttonFont = New-Object System.Drawing.Font("Segoe UI", 9, [System.Drawing.FontStyle]::Bold)
$labelFont = New-Object System.Drawing.Font("Segoe UI", 9)
$anchorTop = [System.Windows.Forms.AnchorStyles]'Top,Left'

function Add-Control {
    param($Control, [int]$X, [int]$Y, [int]$Width, [int]$Height, $Anchor = $anchorTop)
    $Control.Location = New-Object System.Drawing.Point($X, $Y)
    $Control.Size = New-Object System.Drawing.Size($Width, $Height)
    $Control.Font = $labelFont
    $Control.Anchor = $Anchor
    $form.Controls.Add($Control)
    return $Control
}

function Add-Label {
    param([string]$Text, [int]$X, [int]$Y, [int]$Width)
    $label = New-Object System.Windows.Forms.Label
    $label.Text = $Text
    [void](Add-Control $label $X $Y $Width 18)
}

function Add-Button {
    param([string]$Text, [int]$X, [int]$Y, [int]$Width, [string]$Color = '#0055AA', [int]$Height = 30, $Anchor = $anchorTop)
    $button = New-Object System.Windows.Forms.Button
    $button.Text = $Text
    $button.BackColor = [System.Drawing.ColorTranslator]::FromHtml($Color)
    $button.ForeColor = [System.Drawing.Color]::White
    $button.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $button = Add-Control $button $X $Y $Width $Height $Anchor
    $button.Font = $buttonFont
    return $button
}

function Add-Number {
    param([int]$X, [int]$Y, [int]$Minimum, [int]$Maximum, [int]$Value)
    $number = New-Object System.Windows.Forms.NumericUpDown
    $number.Minimum = $Minimum
    $number.Maximum = $Maximum
    $number.Value = $Value
    return (Add-Control $number $X $Y 60 24)
}

$form = New-Object System.Windows.Forms.Form
$form.Text = "Windows LAPS – Einrichtung"
$form.ClientSize = New-Object System.Drawing.Size(1080, 700)
$form.MinimumSize = New-Object System.Drawing.Size(1000, 720)
$form.StartPosition = "CenterScreen"

# Linke Spalte: Angaben
Add-Label "Ziel-OU (DistinguishedName):" 15 12 300
$txtOU = Add-Control (New-Object System.Windows.Forms.TextBox) 15 32 310 24
$btnLocalOU = Add-Button "Lokale OU" 330 30 100 -Height 27
Add-Label "Gruppe zum Lesen und Zurücksetzen (wird bei Bedarf angelegt):" 15 64 415
$txtGroup = Add-Control (New-Object System.Windows.Forms.TextBox) 15 84 415 24
$txtGroup.Text = 'LAPS-Admins'
Add-Label "Name der Gruppenrichtlinie:" 15 116 415
$txtGpo = Add-Control (New-Object System.Windows.Forms.TextBox) 15 136 415 24
$txtGpo.Text = 'Windows LAPS'

Add-Label "Passwortlänge:" 15 172 95
$numLength = Add-Number 110 169 8 64 16
Add-Label "Alter (Tage):" 180 172 80
$numAge = Add-Number 260 169 1 365 30
Add-Label "Verlauf:" 325 172 45
$numHistory = Add-Number 370 169 0 12 5
$chkEncrypt = New-Object System.Windows.Forms.CheckBox
$chkEncrypt.Text = 'Passwörter im AD verschlüsseln (Domänenfunktionsebene ab 2016)'
$chkEncrypt.Checked = $true
$chkEncrypt = Add-Control $chkEncrypt 15 200 415 22
Add-Label "Verwaltetes lokales Konto (leer = integrierter Administrator):" 15 228 415
$txtAccount = Add-Control (New-Object System.Windows.Forms.TextBox) 15 248 415 24
$chkAutoAccount = New-Object System.Windows.Forms.CheckBox
$chkAutoAccount.Text = 'Konto automatisch anlegen (nur Windows 11 24H2 / Server 2025)'
$chkAutoAccount = Add-Control $chkAutoAccount 15 276 415 22

# Linke Spalte: Aktionen
$btnCheck = Add-Button "Status prüfen" 15 308 204 -Height 36
$btnSetup = Add-Button "Fehlendes anlegen" 226 308 204 -Color '#107C10' -Height 36
Add-Label "Einzelne Schritte:" 15 354 415
$btnSchema = Add-Button "Schema erweitern" 15 374 204
$btnSelf = Add-Button "Computer-Selbstrechte" 226 374 204
$btnRead = Add-Button "Leserechte der Gruppe" 15 410 204
$btnReset = Add-Button "Reset-Rechte der Gruppe" 226 410 204
$btnGpo = Add-Button "Richtlinie + Verknüpfung" 15 446 204
$btnAudit = Add-Button "Abrufe überwachen" 226 446 204
$btnShowRights = Add-Button "Berechtigungen anzeigen" 15 482 415
Add-Label "Computername für LAPS-Test:" 15 524 285
$txtComputer = Add-Control (New-Object System.Windows.Forms.TextBox) 15 544 285 24
$txtComputer.Text = $env:COMPUTERNAME
$btnTest = Add-Button "LAPS testen" 310 541 120
$btnExit = Add-Button "Beenden" 15 655 415 -Color '#5A5A5A' -Anchor ([System.Windows.Forms.AnchorStyles]'Bottom,Left')

# Rechte Spalte: Status und Protokoll
$lstStatus = New-Object System.Windows.Forms.ListView
$lstStatus.View = [System.Windows.Forms.View]::Details
$lstStatus.FullRowSelect = $true
$lstStatus.GridLines = $true
$lstStatus.ShowItemToolTips = $true
[void]$lstStatus.Columns.Add('Baustein', 165)
[void]$lstStatus.Columns.Add('Status', 65)
[void]$lstStatus.Columns.Add('Details', 375)
$lstStatus = Add-Control $lstStatus 445 32 620 290 ([System.Windows.Forms.AnchorStyles]'Top,Left,Right')
Add-Label "Status:" 445 12 200
Add-Label "Protokoll:" 445 332 200
$txtLog = New-Object System.Windows.Forms.TextBox
$txtLog.Multiline = $true
$txtLog.ReadOnly = $true
$txtLog.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
$txtLog = Add-Control $txtLog 445 352 620 333 ([System.Windows.Forms.AnchorStyles]'Top,Bottom,Left,Right')
$txtLog.Font = New-Object System.Drawing.Font("Consolas", 9)

$btnLocalOU.Add_Click({
    Invoke-UiAction 'Lokale OU' {
        Import-RequiredModule -Name ActiveDirectory
        $txtOU.Text = Get-LocalComputerOU
        Write-UiLog "Lokale OU: $($txtOU.Text)"
    }
})
$btnCheck.Add_Click({ Invoke-UiAction 'Statusprüfung' { [void](Get-CheckedStatus -Context (Get-SetupContext)) } })
$btnSetup.Add_Click({ Invoke-UiAction 'Einrichtung' { Invoke-CompleteSetup } })
$btnSchema.Add_Click({
    Invoke-UiAction 'Schema' {
        $context = Get-SetupContext
        Import-RequiredModule -Name LAPS
        $missing = @(Get-MissingLapsSchemaAttribute -Context $context)
        if ($missing.Count -eq 0) { Show-Info "Das AD-Schema enthält bereits alle Windows-LAPS-Attribute.`nEine Erweiterung ist nicht notwendig."; return }
        if (-not (Confirm-Action -Text "Das AD-Schema wird für Windows LAPS erweitert.`n`nFehlende Attribute:`n - $($missing -join "`n - ")`n`nACHTUNG: Das gilt für die gesamte Gesamtstruktur und kann NICHT rückgängig gemacht werden.`nErforderlich: Mitgliedschaft in 'Schema-Admins'.`n`nFortfahren?" -Title "Schema-Erweiterung bestätigen")) { return }
        Update-SetupSchema -Context $context
        Write-UiLog "Schema: Erweiterung abgeschlossen."
        Show-Info "Die Windows-LAPS-Schema-Erweiterung wurde durchgeführt." "Erfolg"
    }
})
$btnSelf.Add_Click({ Invoke-UiAction 'Computer-Selbstrechte' { Invoke-SingleStep 'Computer dürfen ihr Passwort im AD speichern' { Set-SetupPermission -Context $context -Type Self } } })
$btnRead.Add_Click({ Invoke-UiAction 'Leserechte' { Invoke-SingleStep 'Passwörter lesen' { Set-SetupPermission -Context $context -Type Read } -NeedsGroup } })
$btnReset.Add_Click({ Invoke-UiAction 'Reset-Rechte' { Invoke-SingleStep 'Passwörter zurücksetzen (Ablaufzeit setzen)' { Set-SetupPermission -Context $context -Type Reset } -NeedsGroup } })
$btnGpo.Add_Click({ Invoke-UiAction 'Gruppenrichtlinie' { Invoke-SingleStep "Gruppenrichtlinie '$($txtGpo.Text.Trim())' anlegen oder anpassen und verknüpfen" { Set-SetupGpo -Context $context; Set-SetupGpoLink -Context $context } -Module GroupPolicy } })
$btnAudit.Add_Click({ Invoke-UiAction 'Überwachung' { Invoke-SingleStep 'Alle Abrufe von LAPS-Passwörtern protokollieren' { Set-LapsAuditing -Context $context } } })
$btnShowRights.Add_Click({ Invoke-UiAction 'Berechtigungen' { Show-LapsPermission } })
$btnTest.Add_Click({ Invoke-UiAction 'LAPS-Test' { Test-LapsForComputer } })
$btnExit.Add_Click({ $form.Close() })

$form.Add_Shown({
    $form.Activate()
    foreach ($module in 'LAPS', 'ActiveDirectory', 'GroupPolicy') {
        Write-UiLog "Modul $module`: $(if (Get-Module -Name $module -ListAvailable) { 'verfügbar' } else { 'NICHT verfügbar' })"
    }
    if (-not (Test-IsElevated)) { Write-UiLog "Hinweis: Nicht als Administrator gestartet. Auf einem Domänencontroller schlagen Schema und Rechte dann fehl." }
    if (Get-Module -Name ActiveDirectory -ListAvailable) {
        try {
            Import-Module ActiveDirectory -ErrorAction Stop
            $txtOU.Text = Get-LocalComputerOU
            Write-UiLog "Vorbelegt mit der OU dieses Computers. Bitte prüfen, ob das die richtige OU ist."
        }
        catch { Write-UiLog "OU dieses Computers nicht ermittelbar: $($_.Exception.Message)" }
    }
    Write-UiLog "'Status prüfen' ändert nichts. 'Fehlendes anlegen' zeigt vor jeder Änderung, was passiert."
})

[void]$form.ShowDialog()
$form.Dispose()
#endregion
