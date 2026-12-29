<img src="images/icon.png" width="128" alt="App-Symbol">

# Render Butler

**Das Rendering-Programm, das wirklich einfach ist: In wenigen Minuten vom 3D-Modell zum Top-Bild, auch ohne jede Erfahrung.**

Modell ins Fenster ziehen, Material und Licht anklicken, rendern. Du musst nichts über Kameras, Shader oder Lichtsetzung wissen. Stets zu Diensten.

[English](README.md)

<table>
<tr>
<td><img src="images/robot.jpg" alt="Spielzeugroboter mit leuchtender Lampe"></td>
<td><img src="images/espresso.jpg" alt="Espressomaschine vor Fotohintergrund"></td>
</tr>
<tr>
<td><img src="images/watch.jpg" alt="Armbanduhr auf Weiß"></td>
<td><img src="images/lettering.jpg" alt="Roter 3D-Schriftzug mit Tiefenschärfe"></td>
</tr>
</table>

Gerendert mit Render Butler.

> [!IMPORTANT]
> **Nur für Macs mit Apple-Chip (M1 oder neuer), ab macOS 14.** Läuft nicht auf Intel-Macs, Windows oder Linux.
>
> **Zum Rechnen braucht es [Blender](https://www.blender.org/download/)** (kostenlos, Version 4.2 oder neuer). Getestet mit Blender 5.3.1.

## Funktionen

- **Modelle öffnen:** STEP, 3MF, OBJ, GLB und STL
- **Material:** Lack, Kunststoff, Gummi, Metalle, Glas und mehr, dazu freie Materialien von Poly Haven und ambientCG
- **Licht:** 159 freie HDRI-Beleuchtungen eingebaut oder ein eigenes Softbox-Studio
- **Effekte:** Tiefenschärfe und leuchtende Lampen mit Lichtschein
- **Aufkleber:** Logos und Bilder auf eine Fläche setzen
- **Hintergrund:** transparent, Studioboden, Farbe oder eigenes Foto, mit Schatten und Spiegelung
- **Bild:** bis 8000 × 8000 Pixel als PNG, JPG oder TIF
- Projekte sichern, auf Wunsch samt Modell und Texturen
- Deutsch und Englisch

## Installation

1. [Blender](https://www.blender.org/download/) laden, in den Programme-Ordner ziehen und einmal öffnen.
2. Die ZIP-Datei unter „Releases“ laden und öffnen.
3. „Render Butler“ in den Programme-Ordner ziehen und öffnen. Beim ersten Mal blockiert macOS die App, weil sie nicht von Apple beglaubigt ist.
4. Systemeinstellungen > Datenschutz & Sicherheit öffnen, nach unten scrollen und auf „Dennoch öffnen“ klicken.

Hüpft das Symbol danach nur im Dock, hilft ein Neustart des Macs.

## Erste Schritte

1. „Demo-Projekt öffnen“ anklicken oder ein eigenes Modell ins Fenster ziehen.
2. Ein Teil anklicken, Material wählen, Licht wählen.
3. „Bild rendern“ (⌘R).

Das erste Bild dauert länger, weil einmalig die Grafikkarte vorbereitet wird (bis etwa 1 Minute).

## Was nachgeladen wird

Ins Internet geht die App nur dann, wenn du etwas lädst oder die Update-Suche nutzt:

- **STEP-Unterstützung:** Beim ersten STEP-Modell fragt die App und lädt OpenCascade (etwa 220 MB, von pypi.org).
- **Materialien:** aus der Online-Bibliothek (Poly Haven, ambientCG).
- **Schärfere Lichter:** 2K oder 4K von Poly Haven.
- **Updates:** im Menü „Render Butler“. Die Suche beim Start ist ab Werk ausgeschaltet.

## Wo die App Daten ablegt

Materialien, Beleuchtungen und eigene Vorlagen liegen in `/Users/Shared/Render-Butler-Bibliothek`. Der Ordner gilt für alle Benutzerkonten des Macs gemeinsam. Er bleibt beim Löschen der App erhalten und kann dann ebenfalls gelöscht werden.

## Wie dieses Projekt entstanden ist

Ich bin kein Programmierer. Die Ideen, die Vorgaben und das Testen kommen von mir, den Programmcode habe ich mit Claude Code schreiben lassen, dem KI-Werkzeug von Anthropic.

Fehler kannst du gern unter „Issues“ melden. Ich kann den Code aber nicht selbst anpassen und nicht versprechen, dass ein Wunsch umgesetzt wird. Du darfst das Projekt gern kopieren und selbst weiterentwickeln.

## Lizenz und Dank

Freie Software unter der [GPL 3.0](LICENSE). Gerechnet wird mit [Blender](https://www.blender.org), STEP-Dateien liest [OpenCascade](https://dev.opencascade.org). Beleuchtungen und Materialien: [Poly Haven](https://polyhaven.com) und [ambientCG](https://ambientcg.com) (CC0).

Die Beispielbilder oben fallen nicht unter die GPL. Der Küchenhintergrund stammt von Adobe Stock.

Render Butler ist ein eigenständiges Projekt und steht mit diesen Anbietern nicht in Verbindung.
