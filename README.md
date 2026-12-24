# GmailActions

Quick notification actions for the official Gmail app on iOS (Dopamine rootless, iOS 15+).

Adds buttons when long-pressing or expanding mail notifications from the Lock Screen, Banner, or Notification Center, configurable in Settings.

### Actions
- Mark as Read
- Mark as Read & Archive
- Mark as Read & Delete
- Toggle stock buttons (Archive, Trash, Reply, Reply All)

Changes in Settings apply without a respring. Reopen Gmail if its notification actions have not refreshed. Combined actions perform the secondary operation only when the originating notification can be identified unambiguously.

### Installation
Download the latest `.deb` from the [Releases](https://github.com/teebee1337/GmailActions/releases) page and install it with Sileo, Zebra, or Filza.

### Building
Requires [Theos](https://theos.dev/):
```bash
make package FINALPACKAGE=1
```

### Donations
If you found this useful:

<a href="https://buymeacoffee.com/turkbro" target="_blank"><img src="https://cdn.buymeacoffee.com/buttons/v2/default-yellow.png" alt="Buy Me A Coffee" height="41"></a>
