# PhinIT – PowerShell AD Tools

Sammlung von PowerShell-GUI-Tools (WPF) für die Active-Directory-Administration.

## Tools

| Tool | Version | Zweck | Dokumentation |
|---|---|---|---|
| **easyBITKEYS** | 0.7.3 | BitLocker-Wiederherstellungsschlüssel inkl. Key ID aus AD anzeigen, suchen, filtern, exportieren, entfernen; Computer ohne Schlüssel erkennen | [README](easyBITKeys/README.md) · [CHANGELOG](easyBITKeys/CHANGELOG.md) |
| **easyLAPS** | 0.6.0 | LAPS-Passwörter (Windows LAPS / Legacy / direkt aus AD-Attributen) anzeigen, zurücksetzen, exportieren; lokaler LAPS-Status und Diagnose; LAPS-Übersicht aller Computer; vollständige Einrichtung von Windows LAPS unter `Install/` | [README](easyLAPS/README.md) · [CHANGELOG](easyLAPS/CHANGELOG.md) |

## Ordnerstruktur

```
.
├── README.md            # Diese Übersicht
├── CHANGELOG.md         # Änderungen auf Repository-Ebene
├── SECURITY.md          # Sicherheitshinweise und Meldung von Schwachstellen
├── easyBITKeys/
│   ├── easyBITKEYS.ps1
│   ├── README.md
│   ├── CHANGELOG.md
│   └── LICENSE
└── easyLAPS/
    ├── easyLAPS.ps1
    ├── README.md
    ├── CHANGELOG.md
    ├── LICENSE
    └── Install/         # Optionale LAPS-Einrichtung (Schema, Gruppe, Rechte, GPO, Legacy-MSI)
        └── README.md
```

Laufzeitdaten (`Logs/`, CSV-Exporte, Diagnose-ZIPs) werden neben dem jeweiligen Skript erzeugt und sind per `.gitignore` ausgeschlossen.

Vorgeschlagene Dateinamen der CSV-Exporte (`<Zeitstempel>` = `yyyyMMdd_HHmmss`):

| Tool | Dateiname |
|---|---|
| easyBITKEYS | `BitLocker_Keys_<Zeitstempel>.csv` |
| easyLAPS | `LAPS_Export_<Computer>_<Zeitstempel>.csv`, für alle Computer `LAPS_Export_ALL_<Zeitstempel>.csv`, Übersicht `LAPS_Uebersicht_<Zeitstempel>.csv` |

## Konventionen

- **Keine Versionsnummern in Dateinamen.** Die Version steht im Skript, im jeweiligen `README.md` und im `CHANGELOG.md`.
- Ältere Versionen werden nicht im Repository abgelegt – sie sind über die Git-Historie erreichbar.
- Jede Version erhält im `CHANGELOG.md` einen Eintrag mit Versionsnummer und Datum (kein „Unreleased“-Abschnitt).
- Skripte werden als **UTF-8 mit BOM** gespeichert, damit Umlaute unter Windows PowerShell 5.1 korrekt dargestellt werden.

## Voraussetzungen (allgemein)

- Windows mit **Windows PowerShell 5.1**
- RSAT / ActiveDirectory-Modul
- Tool-spezifische Rechte und Module: siehe README des jeweiligen Tools

## Sicherheit

Beide Tools zeigen hochsensible Daten (Wiederherstellungsschlüssel, Administratorkennwörter) an. Bitte [`SECURITY.md`](SECURITY.md) beachten.

## Lizenz

MIT – siehe `LICENSE` im jeweiligen Tool-Ordner.
