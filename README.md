# gpumon

A small GPU monitor for Windows PCs that run GPU work in WSL. It shows how busy each NVIDIA GPU is, and which WSL programs and Windows apps are on it.

![gpumon with example data](docs/screenshot.png)

## Why

With GPU work in WSL, the usual tools each miss something:

- **Task Manager** and other Windows tools show all WSL work as one process (`vmwp`, the WSL virtual machine) and can miss most of its compute use.
- **`nvidia-smi`** reports correct totals per GPU, but can't list WSL programs.

gpumon combines the sources that do work, in one window.

## What it shows

For each GPU:

- use, VRAM, temperature, power and fan speed
- a live graph of use and VRAM over the last 1, 5 or 10 minutes
- **WSL programs**: command line, CPU, RAM and running time
- **Windows apps**: VRAM, use and engine

Hover over a row to see its full command line. Drag the bottom-right corner of a list to resize it.

## Requirements

- Windows 10 or 11 with WSL 2
- One or more NVIDIA GPUs, with `nvidia-smi` working inside WSL
- Python 3.9 or newer in your default WSL distribution (no packages needed)
- Microsoft Edge, for the app window

It was built and tested on Windows 11 with Ubuntu and two NVIDIA GPUs.

## Install

Clone it to a Windows drive, not inside the WSL file system:

```powershell
git clone https://github.com/elysoto/gpumon.git C:\tools\gpumon
```

Create the shortcut:

```powershell
powershell -ExecutionPolicy Bypass -File C:\tools\gpumon\make_shortcut.ps1
```

Then open **GPU Monitor** in that folder. You can pin it to the taskbar. If you move the folder, run `make_shortcut.ps1` again.

## Use

Opening the shortcut starts the server in WSL and opens the window. Closing the last window stops everything a few seconds later. The window reopens where you left it.

You can also run it without the shortcut, in WSL, and open <http://127.0.0.1:28950> in any browser within a minute:

```bash
python3 gpumon.py
```

Use `--port` to pick another port (`-Port` for `gpumon.ps1`).

## Limits

- **No VRAM per WSL program.** WSL doesn't report it, only the total per GPU.
- **A WSL program's GPU comes from `CUDA_VISIBLE_DEVICES`.** Programs started without it are listed as "not assigned to a card".
- **Different GPU models:** CUDA numbers GPUs fastest first, `nvidia-smi` by slot. If you select GPUs by number, set `CUDA_DEVICE_ORDER=PCI_BUS_ID` so the two match, or select them by UUID.
- **Only your own WSL processes** in the default distribution are listed. Those of other users, such as root, are not.
- **Use per Windows app** comes from Windows' own counters, which undercount compute work. The totals at the top come from `nvidia-smi`.

## Privacy

The server listens only on `127.0.0.1` and refuses requests from other websites. It sends nothing anywhere. Other programs on your PC can read what it shows, including full command lines, while it runs.

## How it works

| File | Role |
|---|---|
| `gpumon.py` | Server in WSL. Reads `nvidia-smi` for the totals and finds programs that have `/dev/dxg` (the WSL GPU device) open |
| `wincollect.ps1` | Reads the Windows GPU counters for Windows apps. Started and stopped by the server |
| `index.html` | The page |
| `gpumon.ps1` | Launcher: starts the server, then opens and places the window |
| `taskbar.ps1` | Gives the window its own taskbar button and icon |
| `make_shortcut.ps1` | Creates the shortcut |
| `make_icon.py` | Redraws the icon (needs Pillow) |

## License

[MIT](LICENSE)
