# Third-Party Licenses & Asset Attributions

This repository includes derived 3D meshes, skeletal animations, and equipment
models sourced from third-party open-source and public-domain libraries. Each
asset directory contains its full verbatim license text and modification notice.

---

## 1. Google GNM (Generative aNthropometric Model) v4.0

- **Author / Licensor:** Google LLC / Google Research
- **License:** Apache License, Version 2.0
- **Source:** [https://huggingface.co/google/gnm-v4](https://huggingface.co/google/gnm-v4) · [https://github.com/google/GNM](https://github.com/google/GNM)
- **Source File & Checksum:** `v4_0/gnm_body.npz` (`SHA-256: 262c7a3ff1a3b28926b3b251324a58c465eace7a8d1950c9da28f41db3556353`)
- **Bundled Derived Files:** `assets/gnm/gnm_body_lod0.glb`, `assets/gnm/gnm_body_lod1.glb`, `assets/gnm/gnm_body_lod2.glb`, `assets/gnm/gnm_full_basis.bin`, `assets/gnm/gnm_metadata.json`
- **Attached License & Notice:**
  - [assets/gnm/LICENSE-APACHE-2.0.txt](assets/gnm/LICENSE-APACHE-2.0.txt)
  - [assets/gnm/NOTICE.txt](assets/gnm/NOTICE.txt)
- **Modifications (Apache 2.0 §4(b)):** Converted from `.npz` into real-time glTF/GLB LOD 0 (13,689 tris, 6 UDIM surfaces, 28 transferred GNM identity/expression blend shapes), LOD 1 (3,699 tris), LOD 2 (460 tris, 2-bone GPU weights), and `gnm_full_basis.bin` (compact zlib-compressed sparse int16 basis pack of all 352 official GNM v4 identity modes + 64-joint `joint_identity_basis` for pure-Godot parametric modeling & Linear Blend Skinning), with finger deformation weights folded into `left_hand`/`right_hand` while retaining all 24 twist deformation joints.

---

## 2. Quaternius — Universal Animation Library 1 & 2 (Free Standard Versions)

- **Author:** Tomás Laulhé (`@Quaternius`, [https://quaternius.com](https://quaternius.com))
- **License:** CC0 1.0 Universal (Public Domain Dedication)
- **Sources:**
  - [Universal Animation Library](https://quaternius.com/packs/universalanimationlibrary.html) ([itch.io](https://quaternius.itch.io/universal-animation-library))
  - [Universal Animation Library 2](https://quaternius.com/packs/universalanimationlibrary2.html) ([itch.io](https://quaternius.itch.io/universal-animation-library-2))
- **Bundled Derived Files:** `assets/animations/quaternius_gnm_anims.json` (21 locomotion and combat animation clips retargeted onto the 64-joint GNM v4 runtime skeleton)
- **Attached License:** [assets/animations/LICENSE-CC0-1.0.txt](assets/animations/LICENSE-CC0-1.0.txt)

---

## 3. Quaternius — Medieval Weapons Pack & Ultimate RPG Items Pack

- **Author:** Tomás Laulhé (`@Quaternius`, [https://quaternius.com](https://quaternius.com))
- **License:** CC0 1.0 Universal (Public Domain Dedication)
- **Sources:**
  - [Medieval Weapons Pack](https://quaternius.com/packs/medievalweapons.html)
  - [Ultimate RPG Items Pack](https://quaternius.com/packs/ultimaterpg.html)
- **Bundled Derived Files:** `assets/outfits/quaternius/*.glb` and `assets/outfits/quaternius/lod2/*.glb` (22 scaled, grip-aligned, opaque glTF/GLB weapon, shield, headgear, and torso armor meshes)
- **Attached License:** [assets/outfits/quaternius/LICENSE-CC0-1.0.txt](assets/outfits/quaternius/LICENSE-CC0-1.0.txt)

---

## 4. MakeHuman Community — CC0 Skin/Eye Textures & Clothing/Hair Asset Packs

- **Authors:** MakeHuman Community contributors (`bobby_03`, `mindfront`, `donitz`, `rehmanpolanski`, `grinsegold`, `culturalibre`, `cortu`, and the MakeHuman Project base mesh team)
- **License:** CC0 1.0 Universal (Public Domain Dedication)
- **Source:** [MakeHuman Community Asset Packs Index](https://static.makehumancommunity.org/assets/assetpacks/index.html) (`skins01`, `eyes01`, `suits02`, `hats02`, `hair01`, and MakeHuman base topology)
- **Bundled Derived Files:**
  - `assets/textures/gnm_skin_albedo.png` — Cycles-baked from `bobby_03_young_female_hairless` (`skins01`) onto Google GNM v4 Surface 0 UVs and luminance-normalized for runtime skin-tone tinting.
  - `assets/textures/gnm_eye_albedo.png` — Remapped from `mindfront_brown_eye_02` (`eyes01`) onto Google GNM v4 eye UDIM coordinates.
  - `assets/outfits/makehuman/*.glb` & `assets/outfits/makehuman/lod2/*.glb` — Fitted, textured, and GNM-skinned/attached outfits & hair: `mh_monk_robe.glb` (`donitz_monk_robe`), `mh_viking_tunic.glb` (`rehmanpolanski_viking_tunic`), `mh_viking_pants.glb` (`rehmanpolanski_viking_pants`), `mh_viking_boots.glb` (`rehmanpolanski_viking_boots`), `mh_corinthian_helmet.glb` (`grinsegold_corinthian_helmet`), `mh_warrior_helmet.glb` (`culturalibre_warrior_helmet`), `mh_hair_bun.glb` (`rehmanpolanski_hair_bun_brown`), and `mh_hair_short.glb` (`cortu_short_messy_hair`).
- **Attached Licenses:**
  - [assets/textures/LICENSE-CC0-1.0.txt](assets/textures/LICENSE-CC0-1.0.txt)
  - [assets/outfits/makehuman/LICENSE-CC0-1.0.txt](assets/outfits/makehuman/LICENSE-CC0-1.0.txt)

---

## 5. Godot Engine 4.8

- **License:** MIT License ([https://godotengine.org/license/](https://godotengine.org/license/))
- Runtime engine used to build and execute this project (not redistributed in source).
