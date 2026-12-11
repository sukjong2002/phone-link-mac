<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/banner-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="docs/banner-light.svg">
    <img alt="PhoneLinkMac — Your Android phone, natively on macOS" src="docs/banner-light.svg" width="840">
  </picture>
</p>

<p align="center">
  <a href="https://github.com/sukjong2002/phone-link-mac/releases">
    <img src="docs/download-button.svg" alt="Download for macOS" height="42">
  </a>
</p>

<p align="center">
  <img alt="macOS 15+" src="https://img.shields.io/badge/macOS-15%2B-1D4ED8?style=flat-square&logo=apple&logoColor=white">
  <img alt="Apple Silicon & Intel" src="https://img.shields.io/badge/Arch-Apple%20Silicon%20%26%20Intel-334155?style=flat-square">
  <img alt="Swift 6" src="https://img.shields.io/badge/Swift-6-F05138?style=flat-square&logo=swift&logoColor=white">
  <a href="LICENSE"><img alt="License: MIT" src="https://img.shields.io/badge/License-MIT-16A34A?style=flat-square"></a>
</p>

<p align="center">
  <a href="#features">Features</a> ·
  <a href="#install">Install</a> ·
  <a href="#privacy">Privacy</a> ·
  <a href="#build-from-source">Build</a>
</p>

---

**PhoneLinkMac** is an unofficial, native SwiftUI macOS client for Microsoft **Phone Link** / **Link to Windows**. Connect your Android phone directly from a Mac with just your Microsoft account — no Windows PC required.

> [!NOTE]
> Unofficial project, not affiliated with Microsoft. Because it uses a private protocol, upstream server or phone app updates may break compatibility.

## Features

<table>
  <tr>
    <td width="50%">
      <strong>💬 Messages</strong><br>
      Sync SMS, MMS, and RCS threads; reply, start new chats, save attachments, and match macOS Contacts names.
    </td>
    <td width="50%">
      <strong>🔔 Notifications</strong><br>
      Real-time sync with macOS Notification Center, including inline replies and two-way dismiss.
    </td>
  </tr>
  <tr>
    <td width="50%">
      <strong>🖼️ Photos</strong><br>
      Browse recent photos from your phone and download full-resolution originals directly to your Mac.
    </td>
    <td width="50%">
      <strong>📁 Files</strong><br>
      Explore phone storage, download files, and share files in both directions between Mac and phone.
    </td>
  </tr>
  <tr>
    <td width="50%">
      <strong>📋 Clipboard</strong><br>
      Two-way copy &amp; paste across Mac and phone for plain text, HTML, and images.
    </td>
    <td width="50%">
      <strong>🖥️ Native macOS</strong><br>
      Menu bar controls, battery &amp; network status, ring phone, launch at login, and English / Korean UI.
    </td>
  </tr>
</table>

## Requirements

- **Mac**: macOS 15 Sequoia or later (Apple Silicon & Intel)
- **Phone**: Android phone with **Link to Windows** (tested on Samsung Galaxy S25+; clipboard and file features depend on device/OEM support)
- **Account**: Microsoft account signed in on Link to Windows

## Install

1. Download `PhoneLinkMac-<version>-universal.dmg` from [Releases](https://github.com/sukjong2002/phone-link-mac/releases).
2. Open the DMG and drag **PhoneLinkMac.app** into **Applications**.
3. Launch **PhoneLinkMac**, sign in once with your Microsoft account, and scan the QR code once in **Link to Windows** on your phone.

<details>
<summary>First launch blocked by macOS Gatekeeper? (Unnotarized build)</summary>

Releases are not notarized with a paid Apple Developer ID, so macOS may block opening after downloading or updating.

- Verify the download (optional): `shasum -a 256 -c PhoneLinkMac-<version>-universal.dmg.sha256`
- Open **System Settings → Privacy & Security** and click **Open Anyway** (or run `xattr -d com.apple.quarantine /Applications/PhoneLinkMac.app`).
- DMG builds use the macOS login keychain. If you are switching from a local Xcode build (data protection keychain), you may need to pair your phone again.

</details>

## Privacy

- All traffic goes directly between your Mac, Microsoft services, and your phone — no third-party servers.
- Registration tokens are stored in your Mac's keychain (local to this Mac) and removed when you unlink.
- Message and photo caches are encrypted on disk.
- Authentication error logs use HTTP status, response size, and allowlisted error codes. Nano frame errors record framing metadata.
- Downloaded files, received file shares, saved message attachments, and saved original photos receive macOS quarantine attributes before appearing at their destination.
- See the [security policy](SECURITY.md) for supported versions and vulnerability reporting.

## Build from Source

Requires **Xcode 16+** (or a Swift 6 toolchain for `PhoneLinkKit` tests).

- **Xcode**: Open `PhoneLinkMac.xcodeproj`, select the **PhoneLinkMac App** scheme, choose your Signing Team (or set `DEVELOPMENT_TEAM` in a gitignored `Local.xcconfig`), and press **Run (⌘R)**.
- **CLI / DMG**:
  ```bash
  ./Build-LocalApp.sh        # Local debug .app (.build/PhoneLinkMac.app)
  ./Build-DMG.sh             # Universal Release .dmg (.build/dist/)
  swift run PhoneLinkKitTests
  ```

<details>
<summary>Architecture, signing & release details</summary>

The protocol stack is packaged as the `PhoneLinkKit` Swift library (`PLWire`, `PLAuth`, `PLRelay`, `PLNano`, `PLFeatures`) under `Sources/`, separate from the SwiftUI app (`Sources/PhoneLinkMac/`).

- **Custom signing identity**: `PHONELINK_SIGNING_IDENTITY="<name or SHA-1>" ./Build-DMG.sh`
- **Draft GitHub Release** (for an existing `v<version>` tag): `PHONELINK_SIGNING_IDENTITY="<name or SHA-1>" ./Build-DMG.sh --release`
- **Protocol & on-device test log**: see [docs/VERIFICATION.md](docs/VERIFICATION.md) (Korean).

</details>

## Contributing & License

Issues and pull requests are welcome — please make sure `swift run PhoneLinkKitTests` passes before opening a PR.

Licensed under the [MIT License](LICENSE).
