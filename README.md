<p align="center">
  <img width="128" height="128" alt="LaunchNow" src="https://github.com/user-attachments/assets/b4bf72d3-a272-44ad-ab9a-d02248a9fa67" />
</p>

<h1 align="center">LaunchNow</h1>

<p align="center">
  <a href="https://github.com/AndreaKevinGuo/LaunchNow/blob/main/LICENSE"><img src="https://img.shields.io/github/license/AndreaKevinGuo/LaunchNow" alt="License" /></a>
  <a href="#"><img src="https://img.shields.io/badge/language-Swift-orange.svg" alt="Language" /></a>
  <a href="https://github.com/AndreaKevinGuo/LaunchNow/releases"><img src="https://img.shields.io/github/downloads/AndreaKevinGuo/LaunchNow/total" alt="Downloads" /></a>
</p>

---

<a name="readme-en"></a>

**LaunchNow** is an alternative macOS Launchpad application built with native Swift, SwiftUI, and AppKit. It provides a fast, fluid, customizable launchpad experience with both **Tahoe-style (Windowed)** and **Classic-style (Fullscreen)** interfaces.

### Read First!
Hi, I'm Kevin, the developer of LaunchNow, currently I've turned to a windows laptop and a iPad as my main devices, so I don't really use mac a lot, so that I might not upadte this app frequently in the future. 
I apologize for this and I hope you could understand, I sincerely gratitude for your support, your like, your stars, and everything from everyone. This repo was nearly my first try and I couldn't imagine that one day it can reach more than 800 stars. Again, I'm truly grateful to everyone.
At last, recently I used AI to build a "final version" of LaunchNow, which is v2.0.0, it greatly improved a lot of things and I think it's a nearly perfect version. Also, I built a Windows version of LaunchNow with the assistant of AI (need to say, I'm really a fan of Launchpad), If you are curious about it, please go to "https://github.com/AndreaKevinGuo/LaunchNow-for-Windows".
    -- Kevin Guo, 2026/12/16

### ✨ Features

- **🎨 Dual Style Support** — Switch seamlessly between Classic Fullscreen Launchpad and Windowed Tahoe Liquid Glass mode
- **⚡️ High-Performance v2.0 Engine** — Off-main-thread Retina icon rasterization, pure CoreGraphics folder thumbnails, isolated 120fps drag & swipe interaction layers, and instant reopen without cache resets
- **📁 Spring-Loaded Folder Management** — Drag an app onto another app or folder to create/add; hover for 2 seconds to automatically spring open the folder and keep dragging to place at any exact slot, rename inline, or ungroup via right-click menu
- **🔄 Icon Rearrangement** — Drag and drop icons within or across pages with cascade overflow and smooth spring animations
- **🔒 Lock Mode** — Hold the `Option` key while dragging to lock other icons in place for effortless folder creation
- **🔍 Smart Instant Search** — Search across all apps (including inside folders) by localized name, English/bundle name, acronyms (e.g. `vsc`), and Chinese Pinyin / initials (e.g. `wx` / `weixin`)
- **⌨️ Global Shortcut & Full Keyboard Navigation** — Configure a system-wide shortcut (no Accessibility permission needed), navigate with Arrow keys / `Tab` / `Shift+Tab`, jump pages with `⌘1`–`⌘9`, and launch with `Return`
- **🖱️ Trackpad Gesture** — Leak-free 4-finger trackpad pinch gesture support with interactive fullscreen preview
- **🧭 Menu Bar & Launch at Login** — Optional menu bar icon, native Launch at Login (`SMAppService`), and silent background startup option
- **🧹 Hidden Apps & Quick Context Menus** — Right-click any app or folder to open, show in Finder, move to folder, hide, rename, or ungroup
- **📦 Portable Backup (Import / Export)** — Export and restore layout, folders, hidden apps, and preferences via portable JSON (with full legacy export folder support)
- **📐 Deep Customization** — Adjustable icon scale, material opacity, scroll sensitivity, and custom scanned folders
- **🌍 Multi-language** — Supports 15 languages with full macOS `.loctable` localized app name support

### 📸 Screenshots

<table>
  <tr>
    <td><img width="960" alt="Tahoe Style" src="https://github.com/user-attachments/assets/69eaf1bb-746e-4c9c-9d38-791dbee14194" /></td>
    <td><img width="960" alt="Classic Style" src="https://github.com/user-attachments/assets/c6bffd5c-9dcf-4b1c-8b34-a9d7f964a78d" /></td>
  </tr>
  <tr>
    <td align="center">Tahoe Style (Windowed)</td>
    <td align="center">Classic Mode (Fullscreen)</td>
  </tr>
</table>

### 🚀 Getting Started

#### Installation

1. Download the latest release from the [Releases page](https://github.com/AndreaKevinGuo/LaunchNow/releases/latest)
2. Drag `LaunchNow.app` to your `Applications` folder
3. Launch the app — enable **Launch at Login** and optional **Start silently in background** or **Global Shortcut** right inside Settings

#### Quick Usage

| Action | How |
|---|---|
| **Open / Toggle Launchpad** | Click the Dock icon, optional Menu Bar icon, Global Shortcut, or 4-finger pinch |
| **Launch an app** | Click on the app icon or press `Return` |
| **Rearrange icons** | Drag an app to a new position or page edge |
| **Create / Add to folder** | Drag one app onto another app or folder |
| **Remove from folder** | Open the folder and drag the app outside, or right-click → Remove from Folder |
| **Lock Mode** | Hold `Option` while dragging (locks grid layout for folder operations) |
| **Search** | Type directly (or `⌘F`) — supports localized names, English, acronyms & Pinyin |
| **Turn pages** | Swipe trackpad, scroll mouse wheel, click dots, `Tab` / `Shift+Tab`, or `⌘1`–`⌘9` |
| **Keyboard navigation** | Press `↓` or `Return` to activate, use arrow keys, press `Return` to launch |
| **Settings / Refresh** | `⌘,` opens Settings; `⌘R` rescans apps |
| **Close / Clear Search** | Press `Esc` (clears search first, press again to hide) |

### 🙏 Acknowledgments

Special thanks to all contributors who helped make LaunchNow better:

- Code improvement and optimization by @dizzycoder1112
- Dutch translation by @OABsoftware
- Russian translation by @Leoxoo
- Bulgarian translation by Трифон Иванов
- Japanese translation by @endianoia
- Korean translation by @D-KoLee
- Italian & Turkish translations by @wd006
- Vietnamese translation by @ornithobiograph

### 📄 License

See the [LICENSE](LICENSE) file for details.
