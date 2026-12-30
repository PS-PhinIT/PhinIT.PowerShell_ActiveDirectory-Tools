# easyLAPS – Install

Hilfsdateien zur Einrichtung von LAPS im Active Directory. `LAPS_INSTALL.ps1` lässt sich direkt oder in easyLAPS über **LAPS Setup** starten.

| Datei | Zweck |
|---|---|
| `LAPS_INSTALL.ps1` | Windows-Forms-GUI zur Einrichtung von **Windows LAPS** (OU, Schema, Gruppe, Rechte, Gruppenrichtlinie, Überwachung, Test). |
| `LAPS.x64.msi` | Installer des **Legacy Microsoft LAPS** (AdmPwd). Nur für Altumgebungen ohne Windows LAPS. |

## LAPS_INSTALL.ps1

### Ablauf

1. Als Administrator starten und Ziel-OU, Gruppe und Name der Gruppenrichtlinie angeben.
2. **Status prüfen** zeigt je Baustein, ob er vorhanden ist. Dabei wird nichts geändert.
3. **Fehlendes anlegen** listet alle geplanten Änderungen auf und führt sie nach Bestätigung aus. Danach folgt eine Kontrolle. Vorhandenes bleibt unverändert, ein zweiter Lauf ist unproblematisch.
4. Berechtigte Personen in die Gruppe aufnehmen.
5. Auf einem Gerät der OU `gpupdate /force` und `Invoke-LapsPolicyProcessing` ausführen, danach **LAPS testen**.

| Baustein | Was angelegt wird |
|---|---|
| Ziel-OU | OU mit Löschschutz, falls sie fehlt. Der übergeordnete Container muss vorhanden sein. |
| AD-Schema | Windows-LAPS-Attribute (`Update-LapsADSchema`), danach Warten auf die Replikation |
| Gruppe | Globale Sicherheitsgruppe zum Lesen, Entschlüsseln und Zurücksetzen |
| Rechte | Computer-Selbstrechte, Leserechte und Reset-Rechte auf der OU |
| Gruppenrichtlinie | LAPS-Einstellungen (siehe unten). Abweichende Werte einer vorhandenen Richtlinie werden vor der Änderung angezeigt. |
| Verknüpfung | Verknüpfung mit der OU; eine deaktivierte Verknüpfung wird aktiviert |
| LAPS-Vorlagen | `LAPS.admx`/`.adml` im zentralen Speicher, falls es einen gibt |

### Einstellungen der Gruppenrichtlinie

| Einstellung | Wert |
|---|---|
| Sicherung | Active Directory |
| Komplexität | Groß-/Kleinbuchstaben, Zahlen, Sonderzeichen |
| Länge, Alter, Verlauf | aus der Oberfläche (Standard: 16 Zeichen, 30 Tage, 5 frühere Passwörter) |
| Verschlüsselung | an, sofern die Domänenfunktionsebene mindestens 2016 ist; entschlüsseln darf die angegebene Gruppe |
| Konto | integrierter Administrator oder das angegebene Konto |
| Konto automatisch anlegen | optional, nur Windows 11 24H2 und Server 2025 |
| DSRM-Passwort | wird gesichert, wenn die OU „Domain Controllers“ angegeben ist |

### Einzelne Schritte

Schema, Rechte und Richtlinie lassen sich auch einzeln ausführen. Zusätzlich:

| Schaltfläche | Zweck |
|---|---|
| Abrufe überwachen | Protokolliert Abrufe durch „Jeder“ als Ereignis 4662 (`Set-LapsADAuditing`). Auf den Domänencontrollern muss die Richtlinie „Verzeichnisdienstzugriff“ aktiv sein. |
| Berechtigungen anzeigen | Konten, die LAPS-Passwörter lesen dürfen (`Find-LapsADExtendedRights`) |
| LAPS testen | Zeigt Konto, Quelle, Entschlüsselungsstatus, Passwortlänge und Zeiten – **nicht** das Passwort |

## Voraussetzungen

- Windows PowerShell 5.1 (unter PowerShell 7 startet sich das Skript darin neu)
- Windows-LAPS-Modul (`LAPS`): Windows 10/11 bzw. Server 2019 oder neuer mit Update ab April 2023
- RSAT: ActiveDirectory und Gruppenrichtlinienverwaltung. Fehlende Module installiert das Tool nach Rückfrage, wenn es als Administrator läuft.
- Schema-Erweiterung: Mitglied der Gruppe **Schema-Admins**
- Alle anderen Schritte: Domänen-Admin oder gleichwertige Rechte

## Wichtige Hinweise

- Eine Schema-Erweiterung ist forest-weit und **nicht rückgängig zu machen** – vorher Backup/Change-Prozess beachten.
- LAPS verwaltet nur das Passwort. Das lokale Konto muss vorhanden und aktiviert sein; auf Windows-Clients ist der integrierte Administrator normalerweise deaktiviert.
- Mit Containern wie `CN=Computers` lässt sich keine Gruppenrichtlinie verknüpfen. Geräte dafür in eine OU verschieben.
- Bei `AllSigned`-Richtlinie das Skript nach Anpassungen neu signieren.
- Legacy Microsoft LAPS ist von Microsoft abgekündigt. Legacy und Windows LAPS nicht für dasselbe Konto parallel betreiben.

## Referenzen

- Windows LAPS – AD-Szenario: https://learn.microsoft.com/en-us/windows-server/identity/laps/laps-scenarios-windows-server-active-directory
- `Update-LapsADSchema`: https://learn.microsoft.com/en-us/powershell/module/laps/update-lapsadschema
- `Set-LapsADComputerSelfPermission`: https://learn.microsoft.com/en-us/powershell/module/laps/set-lapsadcomputerselfpermission
- `Set-LapsADReadPasswordPermission`: https://learn.microsoft.com/en-us/powershell/module/laps/set-lapsadreadpasswordpermission
- `Set-LapsADResetPasswordPermission`: https://learn.microsoft.com/en-us/powershell/module/laps/set-lapsadresetpasswordpermission
- `Set-LapsADAuditing`: https://learn.microsoft.com/en-us/powershell/module/laps/set-lapsadauditing
- `Find-LapsADExtendedRights`: https://learn.microsoft.com/en-us/powershell/module/laps/find-lapsadextendedrights
- Richtlinieneinstellungen: https://learn.microsoft.com/en-us/windows-server/identity/laps/laps-management-policy-settings
- Legacy-LAPS-Szenarien: https://learn.microsoft.com/en-us/windows-server/identity/laps/laps-scenarios-legacy
