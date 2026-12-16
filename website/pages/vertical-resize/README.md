---
title: Vertical Resize Cinnamon Extension
description: Resize the focused window to full width and a percentage of the screen height with a keyboard shortcut
order: 100
---

# Vertical Resize — Cinnamon extension

Resizes the currently focused window to full width and a percentage of the
screen height, aligned to the top or bottom edge of the screen.

## Defaults

| Action | Shortcut | Height |
|---|---|---|
| Resize at the top | `Super + g` | 60% |
| Resize at the bottom | `Super + b` | 40% |

The shortcut and the percentage (0–100) are configurable in the extension's
settings dialog.

## Files

| File | Description |
|---|---|
| [extension.js](./extension.js) | Main extension logic |
| [metadata.json](./metadata.json) | Extension metadata and UUID |
| [settings-schema.json](./settings-schema.json) | Settings dialog schema |

## Install

Download the three files above into a directory named
`vertical-resize@local` inside `~/.local/share/cinnamon/extensions/`, or link
this directory into the user extensions folder:

```sh
ln -s "$PWD" ~/.local/share/cinnamon/extensions/vertical-resize@local
```

Then restart Cinnamon (`Alt + F2`, type `r`, press Enter) and enable
**Vertical Resize** under *Settings → Extensions*.

## Uninstall

Disable the extension in *Settings → Extensions*, then remove the symlink:

```sh
rm ~/.local/share/cinnamon/extensions/vertical-resize@local
```

## Notes

- The width and height are taken from the work area of the monitor that
  contains the focused window (the area not covered by panels), so the window
  spans the full available width.
- Maximized and fullscreen windows are ignored.
- Pressing a shortcut again simply re-applies the same geometry; there is no
  toggle/restore behavior.
