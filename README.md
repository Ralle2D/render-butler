<img src="images/icon.png" width="128" alt="App icon">

# Render Butler

**The rendering app that is truly easy: from 3D model to a top-quality picture in minutes, even with no experience at all.**

Drag in your model, click a material and a light, render. You don’t need to know anything about cameras, shaders or lighting setups. At your service.

[Deutsch](README.de.md)

<table>
<tr>
<td><img src="images/robot.jpg" alt="Toy robot with a glowing lamp"></td>
<td><img src="images/espresso.jpg" alt="Espresso machine in front of a photo background"></td>
</tr>
<tr>
<td><img src="images/watch.jpg" alt="Wristwatch on white"></td>
<td><img src="images/lettering.jpg" alt="Red 3D lettering with depth of field"></td>
</tr>
</table>

Rendered with Render Butler.

> [!IMPORTANT]
> **Only for Macs with Apple silicon (M1 or newer), macOS 14 or later.** It does not run on Intel Macs, Windows or Linux.
>
> **It needs [Blender](https://www.blender.org/download/) for rendering** (free, version 4.2 or newer). Tested with Blender 5.3.1.

## Features

- **Open models:** STEP, 3MF, OBJ, GLB and STL
- **Materials:** paint, plastic, rubber, metals, glass and more, plus free materials from Poly Haven and ambientCG
- **Lighting:** 159 free HDRI lightings built in, or your own softbox studio
- **Effects:** depth of field and glowing lamps with a halo
- **Stickers:** put logos and images on a face
- **Background:** transparent, studio floor, color or your own photo, with shadow and reflection
- **Output:** up to 8000 × 8000 pixels as PNG, JPG or TIF
- Save projects, optionally including model and textures
- English and German

## Installation

1. Download [Blender](https://www.blender.org/download/), drag it into “Applications” and open it once.
2. Download the ZIP file under “Releases” and open it.
3. Drag “Render Butler” into “Applications” and open it. The first time, macOS blocks the app because it is not notarized by Apple.
4. Open System Settings > Privacy & Security, scroll down and click “Open Anyway”.

If the icon then only bounces in the Dock, restart the Mac.

## First steps

1. Click “Open demo project” or drag your own model into the window.
2. Click a part, choose a material, choose the lighting.
3. “Render image” (⌘R).

The first picture takes longer because the graphics card is prepared once (up to about 1 minute).

## What gets downloaded

The app only goes online when you download something or use the update check:

- **STEP support:** with your first STEP model the app asks and downloads OpenCascade (about 220 MB, from pypi.org).
- **Materials:** from the online library (Poly Haven, ambientCG).
- **Sharper lighting:** 2K or 4K from Poly Haven.
- **Updates:** in the “Render Butler” menu. The check at launch is off by default.

## Where the app stores data

Materials, lighting and your own presets are kept in `/Users/Shared/Render-Butler-Bibliothek`. The folder is shared by all user accounts on the Mac. It stays when you delete the app, and you can then delete it as well.

## How this project was made

I am not a programmer. The ideas, the requirements and the testing are mine, the code was written with Claude Code, the AI tool made by Anthropic.

Feel free to report bugs under "Issues". I can't change the code myself, though, and I can't promise that a request will be implemented. You are welcome to fork the project and develop it further.

## License and credits

Free software under the [GPL 3.0](LICENSE). Rendering by [Blender](https://www.blender.org), STEP files are read by [OpenCascade](https://dev.opencascade.org). Lighting and materials: [Poly Haven](https://polyhaven.com) and [ambientCG](https://ambientcg.com) (CC0).

The example pictures above are not covered by the GPL. The kitchen background is from Adobe Stock.

Render Butler is an independent project and is not affiliated with these providers.
