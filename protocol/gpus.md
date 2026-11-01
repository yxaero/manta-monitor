# Multiple GPUs: panel list, one GPU to the pad (Milestone 2)

Normative for every host that feeds the shared panel (`ui/`): Windows (.NET),
macOS (native Swift), Linux (native Python). The SYSMON wire format does not
change - the pad still has exactly one GPU slot (bytes 4, 6, 9 of page 0,
`sysmon-v1.md`). What changes is that the app **shows every GPU** and the user
**chooses which one is sent**.

## Rule

1. Every host lists **all** GPUs it can see, in **system order** (below).
2. The panel shows all of them.
3. Exactly one is sent to the pad. **Default: the first GPU in system order.**
4. The user can pick another in Settings; the choice persists.

### System order, per host

| Host | "First GPU on the system" | List refreshed | Notes |
|---|---|---|---|
| Windows | DXGI adapter order (`IDXGIFactory1::EnumAdapters1`), software adapters (`DXGI_ADAPTER_FLAG_SOFTWARE`, "Microsoft Basic Render Driver") skipped | At startup | Adapter 0 is the one driving the primary display. GPUs LibreHardwareMonitor sees but DXGI does not are appended after, in LHM order. DXGI adapters LHM has no node for (no readings, no id) are not listed. |
| macOS | IORegistry order of `IOAccelerator` services | Every poll | Apple Silicon has exactly one. |
| Linux | `/sys/class/drm/cardN` in numeric N order (connectors like `card0-HDMI-A-1` are not GPUs) | Every 10 s | Cards whose driver is not a GPU (`simpledrm`, `efidrm`, `vkms`, `evdi`, ...) are skipped, as Windows skips the software adapter. NVIDIA GPUs with no DRM card (proprietary driver without `nvidia-drm`) are appended after, in PCI address order. |
| Steam Deck plugin | The first `/sys/class/drm/cardN` that amdgpu drives (has `gpu_metrics` or `gpu_busy_percent`), used for **every** GPU field | - | No list, no selector: it has its own Decky UI and one APU. |

On a laptop whose built-in screen is driven by the integrated GPU, that iGPU
is first on Windows and Linux, so Auto sends it rather than the discrete card.
The user picks the discrete card once in Settings.

## Snapshot (host -> panel, every poll)

Additive. Existing fields keep their meaning.

```jsonc
{
  "gpus": [                       // ALL GPUs, system order. [] if none. One entry on a 1-GPU machine.
    {
      "id": "string",             // stable across restarts where the platform allows (see below)
      "name": "NVIDIA GeForce RTX 3090",
      "vendor": "nvidia|amd|intel|apple|other",
      "integrated": true,         // best effort; false when unknown
      "load": 12.0,               // %      (null = no reading; 0 is a real 0)
      "temp": 45.0,               // degC
      "hotspot": 52.0,            // degC
      "power": 31.2,              // W
      "clock": 1.2,               // GHz
      "vramUsed": 1.4,            // GB
      "vramTotal": 24.0           // GB, see below
    }
  ],
  "gpu": { /* the entry being sent to the pad: same object/fields as gpus[i];
              all-null fields (no id/name) when gpus is empty */ },
  "gpuSel": {
    "index": 0,                   // index into gpus of the GPU sent; -1 when gpus is empty
    "id": "string|null",          // its id; null when gpus is empty
    "auto": true,                 // true when the setting is unset (default = first)
    "missing": false              // true when a saved choice matched nothing and we fell back to gpus[0]
  },
  "host": { "gpuName": "..." }    // = gpu.name, recomputed every poll (never cached from startup)
}
```

- `gpu` stays the single source for everything that existed before: the SYSMON
  encoder (pad bytes 4/6/9), the tray / menu-bar GPU metric, FPS placement, and
  any older panel. So the tray and the pad always show the **same** GPU.
- Field units and null rules are unchanged from today's `gpu` object.
- **`vramTotal`** is the card's own memory pool in GB, an APU's BIOS carve-out
  included (Windows and Linux report the AMD iGPU's 0.5 GB, for example). It is
  null only when the GPU has no pool of its own (Apple Silicon, Intel iGPUs).
  It is a property of the card: hosts keep reporting the last known value
  while live readings are unavailable (a runtime-suspended laptop dGPU, a
  vendor tool backing off), so the panel layout does not flip.
- **`power`** is the GPU's own draw: board power for a discrete card. For an
  integrated GPU it is a reading of the GPU itself or null, never the shared
  package: AMD APUs report only socket-level figures (LibreHardwareMonitor's
  `GPU Core` / `GPU SoC`, amdgpu's `PPT` hwmon node), so Windows and Linux
  send null for them. The panel labels this figure BOARD POWER.
- Linux reads an idle laptop dGPU that is neither shown nor sent at most every
  30 s, so it can autosuspend; its live fields may be that old while the panel
  is hidden. Opening the panel reads it at once.
- A panel that receives no `gpus` (an older host, e.g. the legacy Electron
  build) treats it as `[gpu]` with `gpuSel = {index: 0, auto: true}`.

### `id`

Must be stable across app restarts and must distinguish two identical cards.

| Host | id |
|---|---|
| Windows | LibreHardwareMonitor `Identifier` (e.g. `/gpu-nvidia/0`) - positional: N follows the vendor driver's enumeration |
| macOS | `<model>#<n>`, n = occurrence index among accelerators with the same model (Apple Silicon: one entry) |
| Linux | PCI address from the card's `device` symlink, e.g. `pci-0000:03:00.0`; `card<N>` if not PCI |

Windows and Linux ids name a **position**, not a card: pull the chosen card
and the next one can take its id. That is why the setting stores the name too.

## Setting

Key **`mantaGpu`** in `settings.json`:

- `null` (or absent) - **Auto**: send `gpus[0]`.
- `{"id": "...", "name": "..."}` - send that GPU.

Anything else - `{}`, empty strings, a bare string - reads as Auto.

Resolution, every poll, identical on all hosts:

1. `mantaGpu` null -> index 0, `auto: true`.
2. Else the entry whose `id` equals `mantaGpu.id` **and** whose `name` equals
   `mantaGpu.name` (or any name, when no name was saved). An id alone is not
   trusted: after a card is removed or swapped, another card can hold that id.
3. Else, if **exactly one** entry has `name == mantaGpu.name`, that one (ids
   shift when cards move slots; a name alone cannot separate identical cards).
4. Else index 0 with `missing: true`. The saved choice is **kept**, so the GPU
   is picked again automatically when it comes back - at the next list
   refresh (table above); on Windows that is the next start.
5. `gpus` empty -> `gpu` all-null, `gpuSel = {index: -1, id: null, auto:
   (mantaGpu is null), missing: false}` - there is no `gpus[0]` to fall back to.

`protocol/gpu-selection-vectors.json` holds this rule as test cases. Every
implementation is checked against it: Windows (`--check-protocol`), macOS
(`--selftest-gpus <file>`), Linux (`linux/tests/test_selection.py`), and the
Electron mock plus the panel's click preview (`scripts/check-gpu-selection.js`).
Change the rule here and in that file together. A run that checked nothing is
a failure, not "passed: 0/0": a missing or unreadable file, or a missing or
empty `cases` array, fails every runner.

The panel sets it with `window.monitor.set('mantaGpu', null)` or
`window.monitor.set('mantaGpu', {id, name})`. Hosts apply it live (next poll),
persist it, and include it in `init.settings`.

`gpuOverride` (an unreleased Windows-only name-substring setting) is removed;
`mantaGpu` replaces it.

## Panel

- **Compact**: one GPU row per entry. The row being sent is tagged (e.g.
  `MANTA`) and carries the FPS readout (FPS is system-wide, shown once). With
  one GPU the row looks as it did before.
- **Full**: one `GPU · <NAME>` section per entry; the sent one tagged.
- **Names**: with 2+ GPUs, cards whose short names collide are told apart as
  `#1`, `#2` in system order, and a GPU with no name is `GPU n`. Every view
  uses the same label (compact row, full-view title, picker, footer), and the
  `#n` is never the part cut off by an ellipsis.
- **Settings > MANTA LINK**: a GPU selector - `AUTO` (labelled with the GPU it
  currently resolves to) plus one choice per GPU (short names). The selector
  is hidden when fewer than 2 GPUs, except on a one-GPU machine while
  `gpuSel.missing`: then it is shown, so `AUTO` can clear the saved choice
  without editing `settings.json`. Whenever `gpuSel.missing` and `gpus` is
  not empty - also on a one-GPU machine, the usual case after a card is
  removed - a note says so (saved GPU not found, sending GPU 1).
- A GPU with no name is saved as `{id, name: null}` and matched by id alone
  (step 2).
- The layout signature includes the GPU list, so a GPU appearing, vanishing or
  being renamed rebuilds the view.

## Bridge additions (Milestone 2)

Optional fields; a panel that does not know them, or a host that does not send
them, behaves as before.

- `init.tray` (Linux only): `false` when the host runs as a plain window
  because no tray is available. The panel then hides the TRAY settings group.
- `link.error` (string): why the link cannot reach a pad, e.g. Linux's
  "permission denied on /dev/hidrawN - install the udev rule". The panel shows
  it under Settings > DEVICE, and in the footer when sending is on but nothing
  is connected. Hosts clear it when sending is turned off.
