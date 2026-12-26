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
- **Drive history:** record free space at startup, when it changes, and at least daily while the app is open. Double-click a reading to see possible matching files, their size changes, timestamps, and app folder hints. Removable drives are included.
- **Apps:** installed applications ordered by the size their installer reported to Windows, with any registered install location. Sizes may be missing or inaccurate.
- **Downloads:** search and filter new files by type and date. History is kept in the app's `storage-tracker-data` folder.
- **Monitoring:** optionally open at Windows sign-in and schedule scans hourly, every six hours, or daily while the app stays open.
- **Review queue:** review older downloads, installers, temporary files, and backups from the largest 300 scanned files. Choose the age threshold, mark paths to keep, and copy a selected file to an archive folder. Keep marks also block the app's Recycle Bin action for that path.
- **Activity search:** search paths, events, and details, or filter by date. Up to 1,000 matching entries are displayed at a time.
- **Compare scans:** choose two saved scans of the same folder to compare totals and changes in folders present in both saved summaries.

Activity, scan snapshots, download records, drive-space samples, folder growth records, and settings are stored in `storage-tracker-data` beside the app. Existing history from `%LOCALAPPDATA%\StorageTracker` is copied into this folder the first time the updated app starts. The data folder is ignored by Git so personal scan history is not published.

See [Research notes](RESEARCH_NOTES.md) for the design decisions and remaining limitations.

## Limits

- The app cannot reliably determine whether a personal file is important. Size and age are clues for a person to review, not a deletion verdict.
- Download tracking begins when the app starts; it does not reconstruct earlier download history. It watches the top level of the current Windows account's Downloads folder.
- While the app is open, it watches Downloads, Desktop, Documents, LocalAppData, Roaming AppData, and the last scanned folder when accessible. Windows can drop watcher events during busy periods. Other locations may have no file explanation unless you scan and watch them.
- Drive history is sampled once a minute while the app is open and at least once at startup. Enable **Open at Windows sign-in** if you want it to launch automatically; it cannot record while Windows is off or while the app is closed.
- Matching file changes and app folder names are clues, not proof of the cause. Changes while the app is closed or outside watched folders may be reported as unknown. Existing files may need a first observed change or a scan before their size difference is known.
- App sizes are estimates from Windows uninstall records, not a full breakdown of each app's files or data. Scan folders such as `%LOCALAPPDATA%`, `%APPDATA%`, or `%PROGRAMDATA%` to inspect their storage tree; the app does not yet reliably attribute every such folder to its app.
- Exact duplicate checks hash only the 300 largest files in the selected scan.
- This prototype uses normal folder traversal. It does not use WizTree's direct NTFS MFT scan, so whole-drive scans can take much longer.
- Scanning a large folder can take time. Access-restricted folders are skipped where Windows denies access.
- Cleanup is always manual. The app never removes files automatically; the explicit cleanup action sends only the selected file to the Recycle Bin after confirmation.
- Archive copies leave the original in place and therefore do not free space. Older saved scans may lack folder summaries for comparison. Folder totals can overlap because folders contain subfolders.

