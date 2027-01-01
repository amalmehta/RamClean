# <img src="docs/images/icon.png" width="64" align="center" alt=""> RamClean

A Mac menu bar app that spots apps eating memory you aren't using, asks before quitting them, and learns your habits so it stops asking about the ones you need.

**Free, with nothing locked.** [Download the latest release](https://github.com/amalmehta/RamClean/releases/latest/download/RamClean.zip) (macOS 14 or later, Apple silicon and Intel), unzip it and drag RamClean to Applications. It isn't notarized yet, so the first time macOS warns you: open System Settings → Privacy & Security and click **Open Anyway** (on macOS 14, right-click it and choose **Open**).

<!-- support-link (scripts/set-support-link.sh shows it): If it saves you time, you can [pay what you want](https://REPLACE-ME.lemonsqueezy.com/buy/REPLACE-ME), from $0. Paying changes nothing in the app. -->

![RamClean overview](docs/images/overview.png)

```mermaid
flowchart LR
    A[Every 15 s, 30 s while all is calm, once a minute when you're away:<br/>sample processes, memory, CPU, disk, audio] --> B[Group helpers under their app]
    B --> C{Protected?<br/>in front · playing audio ·<br/>terminal running claude ·<br/>busy work tool · always keep}
    C -- yes --> K[Leave it alone]
    C -- no --> D[Deadweight score<br/>rules of thumb + what your answers taught it]
    D -- memory tight and score ≥ 70% --> N[Notification: Quit? Keep? Always keep?]
    N -- your answer --> L[(Habit log + training answers)]
    A --> T{Memory ≥ 85% and tight · CPU ≥ 97% for 2 min · Disk ≥ 99%}
    T -- crossed --> R[Alert with what to quit, clear or move<br/>+ one-tap fix]
    L --> D
    D -- "optional: apps every 15 min,<br/>build folders every 6 h (sooner if the disk will fill in 3 days)" --> AC[Clean up automatically:<br/>quit deadweight apps idle 1 h,<br/>trash old projects' build folders<br/>→ a notice with Undo]
```

| Learns from your answers | Everything in one Settings window (⌘,) |
|---|---|
| ![Model page](docs/images/model.png) | ![Settings](docs/images/settings.png) |

## Links

- [Setup, run and use](docs/INSTRUCTIONS.md)
- [System design](docs/SYSTEM-DESIGN.md)
- [What's where](docs/FILE-STRUCTURE.md)
- [Go-live checklist](docs/GO-LIVE.md): for a paid Pro version later (Developer ID, notarization, Lemon Squeezy and Sparkle); RamClean itself is free (`ProductConfig.isFree`)
- [Product website](site/index.html)
- [Would anyone pay for it?](docs/SUPPORT-TEST.md): the pay-what-you-want test, its bar and tally

## How it was built

How this was built and how it works, with diagrams: [docs/HOW-IT-WAS-BUILT.md](docs/HOW-IT-WAS-BUILT.md)
