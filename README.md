# ProcIt

A Windower 4 addon for Final Fantasy XI that shows what can proc right now in Abyssea, Voidwatch and old Dynamis. It works out by itself which one you are doing.

It is read-only: it never sends packets, commands or chat to other players.

This has been fully tested in abyssea and is in progress for verification in voidwatch and old dynamis.

## Install

1. Put the files in `Windower/addons/procit/`.
2. In game: `//lua load procit`

## What it shows

- **Abyssea**: red, blue and yellow triggers for the time and day the monster was claimed, narrowed down by hints.
- **Voidwatch**: every hint with the abilities, weapon skills and spells that match it, strongest first.
- **Dynamis** (old zones, not Divergence): what procs your target now, your time extensions, and when Nightmare monsters change.

Gold = you can use it now. White = possible. Grey = already tried or not ready.

## Commands

| Command | What it does |
| --- | --- |
| `//pi` | open or close the window |
| `//pi abyssea`, `voidwatch`, `dynamis` | open that tab |
| `//pi mine` | list only what you can use, or everything |
| `//pi reset` | forget hints and tries |
| `//pi auto` | open and close by itself, on or off |
| `//pi status` | say which content it detects |
| `//pi show`, `hide`, `pos <x> <y>` | window controls |

## Credits

The Dynamis monster names in `mobs.lua` come from DynamisHelper by Krizz. See `THIRD-PARTY-NOTICES.txt`.
