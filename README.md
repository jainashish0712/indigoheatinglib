# IndigoLUT

Two dylibs for the Indigo camera app. Each works alone, together, or next to `IndigoThermalFix.dylib`.

| File | What it does | Button |
|---|---|---|
| `IndigoLUT.dylib` | Saves photos without HDR and with the LUT baked in. Indigo's own processing is kept | `LUT` |
| `IndigoLUTPreview.dylib` | Shows the LUT live in the viewfinder. Saved photos are not affected | `VIEW` |

Download both from the `lut-latest` release and add them in Sideloadly. Drag a button if it covers something.

## Getting the dylibs from GitHub

1. Upload this `IndigoLUT` folder to the repo.
2. Once per repo: create `.github/workflows/build-lut.yml` on GitHub with the contents of `build.yml`. GitHub runs build
   files from that folder only.
3. From then on every upload builds both dylibs and puts them in the `lut-latest` release.

## What the buttons say

| Button | Meaning |
|---|---|
| `LUT OFF` | Photos are saved exactly as Indigo made them |
| `LUT ON · 3` | On, and 3 photos have been converted since the app opened |
| `LUT ? save` after a photo | Indigo saved something in a way this tweak does not convert; the photo is unchanged |
| `LUT ? raw-image` (or another type) | The saved file was not a JPEG or HEIC, so it was left alone |
| `LUT ERR` | The last photo could not be converted; the original was saved |
| `VIEW ON` | The LUT is showing in the viewfinder |
| `VIEW … 0` | On, but no viewfinder frame has been seen |
| `VIEW … 1` | Frames are seen, but not the moment they are shown |
| `VIEW … 2` | Frames are caught, but iOS keeps them locked |
| `VIEW –` | Waiting for the `LUT` button, which is off |
| `VIEW HDR` | The viewfinder uses an HLG/PQ signal the LUT cannot read, so it is left alone |
| `VIEW ERR` | The GPU step could not be set up |

## Changing the LUT

Replace `LUT.cube` (keep the name) and rebuild. It must be a 3D `.cube` made for normal Rec.709/sRGB photos, not for
Apple Log. The build fails if the file is not usable.

## Limits

- The LUT is applied to photos as they are saved. Photos already in the library, and edits Indigo makes to them, are not changed.
- Indigo's own gallery may still show the HDR version.
- RAW (DNG) files are never changed.
- Converted photos are sRGB JPEGs, compressed a second time at 95% quality. Date, location and camera details are kept;
  XMP extras are not.
- The preview is close to the saved photo, not identical: Indigo processes the final photo differently.
- The viewfinder's extra HDR brightness is off while the preview is on.
- The preview adds GPU work to every frame. If the phone gets hot, turn `VIEW` off; saved photos still get the LUT.
