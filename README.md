# Storage Tracker

A small Windows desktop app for understanding storage use. It runs locally and only moves a selected file to the Recycle Bin after a separate confirmation.

## Start it

Double-click `Start Storage Tracker.cmd`. It uses Windows PowerShell and the built-in Windows Forms library; no package installation is required.

## What it shows

- **Overview:** used and free space for ready fixed and removable drives.
- **Large files:** choose a folder to scan recursively, then search and filter the 300 largest files by type, sort them, cancel a scan, export CSV, check those largest files for exact duplicates, or open a selected file's location.
- **Map & tree:** browse the scanned folder hierarchy with proportional blocks for subfolders and files. Select a folder to drill into it; click a file block to locate it in File Explorer.
- **File types:** counts and total bytes by extension from the scan; double-click an extension to search it.
- **Activity:** save scan snapshots, compare the 100 largest folders between scans, and record observed file changes with time, path, and estimated size change. Right-click a folder in the tree to exclude it from future scans.
- **Drive history:** record free space at startup, when it changes, and at least daily while the app is open; view a chart and possible watched-folder explanations. Removable drives are included.
- **Apps:** installed applications ordered by the size their installer reported to Windows, with any registered install location. Sizes may be missing or inaccurate.
- **Downloads:** search and filter new files by type and date. History is kept locally under `%LOCALAPPDATA%\StorageTracker\downloads.json`.
- **Monitoring:** optionally open at Windows sign-in and schedule scans hourly, every six hours, or daily while the app stays open.

Activity and scan snapshots are stored locally in `%LOCALAPPDATA%\StorageTracker\activity.json` and `snapshots.json`.
Drive-space samples and folder growth records are stored locally in `drive-history.json` and `folder-history.json`.

## Limits

- The app cannot reliably determine whether a personal file is important. Size and age are clues for a person to review, not a deletion verdict.
- Download tracking begins when the app starts; it does not reconstruct earlier download history. It watches the top level of the current Windows account's Downloads folder.
- Folder activity tracking begins after a scan and runs only while the app is open. It watches the scanned folder and subfolders; Windows can drop watcher events during very busy periods, and the app does not record changes elsewhere on the drive.
- Drive history is sampled once a minute while the app is open and at least once at startup. Enable **Open at Windows sign-in** if you want it to launch automatically; it cannot record while Windows is off or while the app is closed.
- A watched-folder event near a drive-space change is shown as a possible explanation, not proof. Changes outside watched folders are reported as unknown.
- App sizes are estimates from Windows uninstall records, not a full breakdown of each app's files or data. Scan folders such as `%LOCALAPPDATA%`, `%APPDATA%`, or `%PROGRAMDATA%` to inspect their storage tree; the app does not yet reliably attribute every such folder to its app.
- Exact duplicate checks hash only the 300 largest files in the selected scan.
- This prototype uses normal folder traversal. It does not use WizTree's direct NTFS MFT scan, so whole-drive scans can take much longer.
- Scanning a large folder can take time. Access-restricted folders are skipped where Windows denies access.
- Cleanup is always manual. The app never removes files automatically; the explicit cleanup action sends only the selected file to the Recycle Bin after confirmation.

