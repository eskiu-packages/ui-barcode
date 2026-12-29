# Changelog

All notable changes to barcode are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- macOS: a `BarcodeScanner` reads codes from the Mac's camera, with the system's own detector.

### Fixed

- iOS: Interleaved 2 of 5 is read, and UPC-A is reported as `upca` when all formats are asked for
  (macOS too).
- iOS and macOS: the scanner tries again when the app becomes active, and the web one when a camera
  is plugged in or allowed.
- Android: a list with only unknown formats reads none; it read all of them.
- Two codes in front of the camera at once are one call each; every frame reported both again.
- macOS and iOS: a session that fails is `ScanUnavailable`; on a Mac an unplugged camera changes to
  another one, or is `ScanUnavailable` until one is plugged in.
- Android: the preview is upright with the device on its side, and on tablets.
- Codes seen are forgotten after a while; their list grew for as long as it scanned.

## [0.1.7] - 2026-12-25

### Changed

- Depends on ui 0.9.0.

### Fixed

- Android: a scanner view that moves to another place in the tree goes on scanning; leaving while
  the camera opens no longer leaves it on.
- iOS: the camera starts and stops in order, so a quick stop turns it off; `"upca"` alone no longer
  reports EAN-13 codes.
- Formats may have spaces after the commas (`"qr, aztec"`) on every platform.

## [0.1.6]

### Changed

- Depends on ui 0.8.1.

## [0.1.5]

### Changed

- Depends on ui 0.8.0.

### Fixed

- Web: a browser whose `BarcodeDetector` reads no formats, or refuses the formats asked for,
  now reports `ScanUnavailable` from the mounted scanner; before, it showed the camera and
  read nothing.

### Changed

- The README says which platforms read codes, what happens without `BarcodeDetector` (and in
  the desktops' webview builds), and that the package is in Preview, tested against stand-ins.

## [0.1.4]

### Added

- `barcode_supported()`: whether a scanner can read codes here, before one is mounted. False
  on a device without a camera (a simulator), in a browser without `BarcodeDetector` and on
  the desktop. The README's platform table says what each platform does.
- CI builds the example on the native desktop hosts (`tools/ci_desktop.sh`).

### Fixed

- On the native desktop hosts (macOS, Linux, Windows) a `BarcodeScanner` now reports
  `ScanUnavailable` once it is mounted. Before, no `barcode` view was registered there, so the
  box stayed empty and the handler was never called.
