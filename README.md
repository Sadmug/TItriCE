# TItriCE

**TItriCE** is a standalone, real-time **60 FPS** arcade falling-block puzzle game written in pure **24-bit eZ80 ADL Assembly** (`6.2 KB` total) for the **TI-82 Advanced Edition Python** and compatible Texas Instruments eZ80 color calculators (**TI-83 Premium CE** and **TI-84 Plus CE**).

It drives the calculator's 16-bit RGB565 VRAM (`0xD40000`), PL111 LCD VSync controller, hardware timers/RTC, and matrix keypad directly in silicon with **zero OS ROM call dependencies** and **zero external library requirements**.

---

## Screenshots

| Main Menu & Speed Level Select | Live Gameplay (Hold + Ghost Piece) |
| :---: | :---: |
| ![Main Menu](screenshots/menu.png) | ![Gameplay](screenshots/gameplay.png) |
| **In-Screen Controls Reference** | **Anti-Peek Pause Overlay** |
| ![Controls](screenshots/controls.png) | ![Paused](screenshots/paused.png) |

---

## Features

- **Locked 60 FPS Real-Time Engine:** Hardware VSync pacing via the PL111 LCD controller (`0xE30020` / `0xE30028`) with tear-free composite playfield rendering.
- **Direct 320×240 16-Bit RGB565 Graphics:** Custom 3D beveled tiles, hollow color-matched **Ghost Piece**, Next-piece preview, and a built-in 5×7 scalable pixel font renderer.
- **True Replayable 7-Bag RNG:** 32-bit Marsaglia `xorshift32` PRNG (period $2^{32}-1$) with unbiased rejection-sampled Fisher-Yates shuffling, seeded from hardware **General Purpose Timers** (`0xF20000`), **Real-Time Clock** (`0xF80000`), the eZ80 `R` refresh register, and a **48 MHz sub-frame reaction counter** latched at the exact microsecond you press `PLAY`.
- **Hold Mechanic (`mode` / `8`):** Dedicated left-panel `HOLD` container with standard 1-hold-per-drop lockout (dims held piece to steel-gray until your active piece locks).
- **20 Speed Levels (`01`–`20`):**
  - Pick any starting speed level from **`01` to `15`** right on the Main Menu (`LEVEL: < XX >`).
  - Handheld-standard **`+1` speed level every 10 cleared lines**, scaling exponentially up to **60 rows/sec (`1G` Master gravity)** with tightened high-level lock delays and level-multiplied scoring.
- **Responsive Handheld Controls:** Hardware matrix continuous scanning (`MODE_3_CONTINUOUS`) supporting simultaneous multi-key input, **12-frame DAS / 3-frame ARR** horizontal auto-shift, `1G` zip soft-drop, 20-frame floor lock delay (up to 8 move/rotation resets), and 5-point horizontal wall kicks.
- **In-Screen Pause (`math` / `0`):** Freezes all gravity, lock, and DAS timers while hiding the playfield stack behind the pause overlay—requiring **0 bytes** of extra backup VRAM.

---

## Controls

Dual ergonomic bindings let you play either two-handed (`Arrows` + `2nde`/`alpha`/`mode`) or one-handed on the numeric keypad:

| Action | Primary Keys | Numpad Keys |
| :--- | :--- | :--- |
| **Move Left / Right** *(tap or hold for DAS/ARR)* | `◄` / `►` | `4` / `6` |
| **Rotate Clockwise** *(with wall kicks)* | `2nde` (`2nd`) | `9` |
| **Rotate Counter-Clockwise** *(with wall kicks)* | `alpha` | `7` |
| **Soft Drop** *(+1 pt / row)* | `▼` (`Down`) | `2` |
| **Hard Drop** *(+2 pts / row)* | `▲` (`Up`) or `entrer` | `5` |
| **Hold Piece** *(once per drop)* | `mode` | `8` |
| **Pause / Resume** | `math` | `0` |
| **Leave / Quit to OS** | `annul` (`clear`) | — |

*(On the **Main Menu**, use `▲` / `▼` to navigate, `◄` / `►` to adjust starting `LEVEL`, and `entrer` / `2nde` / `5` to confirm.)*

---

## Installation (Calculator)

1. Download or build **[`TITRICE.8xp`](TITRICE.8xp)**.
2. Send `TITRICE.8xp` to your calculator using **[TI Connect CE](https://education.ti.com/en/products/computer-software/ti-connect-ce-sw)** or **[TiLP](http://lpg.ticalc.org/prj_tilp/)**.
3. Launch `TITRICE`:
   - **OS 5.5 / 5.6.3+ (including TI-82 Advanced Edition Python):** Texas Instruments removed `Asm(` from the stock catalog in OS 5.5+. Run **`TITRICE`** through **[arTIfiCE](https://yvantt.github.io/arTIfiCE/)** (v2.1+) or a shell such as **[Cesium](https://github.com/mateoconlechuga/cesium)** (your built-in `Python82` app remains completely untouched).
   - **OS ≤ 5.4 (older CE models):** Run directly via `Asm(prgmTITRICE)` or any CE shell.

---

## Building from Source

No external assembler or C toolchain is required—the repository includes a self-contained two-pass eZ80 ADL assembler and `.8xp` packager requiring only **Python 3**:

```bash
python3 build_8xp.py
```

This assembles [`titrice.asm`](titrice.asm) (`ORG 0xD1A87F`, `0xEF 0x7B` header, entry at `userMem = 0xD1A881`) and outputs a checksum-verified protected program [`TITRICE.8xp`](TITRICE.8xp).

---

## Repository Structure

```text
titrice/
├── TITRICE.8xp       # Ready-to-transfer compiled eZ80 assembly program (6,226 bytes)
├── titrice.asm       # Complete 24-bit eZ80 ADL assembly source code
├── build_8xp.py      # Zero-dependency Python 3 two-pass eZ80 assembler & .8xp packager
├── screenshots/      # Exact 320x240 VRAM captures from hardware-level eZ80 simulation
├── LICENSE           # GNU General Public License v3.0
└── README.md
```

---

## License

Distributed under the **GNU General Public License v3.0**. See [`LICENSE`](LICENSE) for full details.
