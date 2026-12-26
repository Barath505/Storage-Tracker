Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

[System.Windows.Forms.Application]::EnableVisualStyles()

$script:LegacyAppRoot = Join-Path $env:LOCALAPPDATA 'StorageTracker'
$script:AppRoot = Join-Path $PSScriptRoot 'storage-tracker-data'
$script:PersistenceMessages = [System.Collections.Generic.List[string]]::new()
try {
    if (-not (Test-Path -LiteralPath $script:AppRoot -PathType Container)) { [void](New-Item -ItemType Directory -Path $script:AppRoot -Force -ErrorAction Stop) }
} catch {
    $script:AppRoot = $script:LegacyAppRoot
    $script:PersistenceMessages.Add("The app folder is not writable; using LocalAppData. $($_.Exception.Message)")
}
$script:HistoryPath = Join-Path $script:AppRoot 'downloads.json'
$script:DownloadRows = [System.Collections.Generic.List[object]]::new()
$script:Watcher = $null
$script:ChangeWatcher = $null
$script:FolderIndex = @{}
$script:FolderSizes = @{}
$script:TopScanFiles = @()
$script:ScanRoot = ''
$script:ActivityRows = [System.Collections.Generic.List[object]]::new()
$script:SnapshotRows = [System.Collections.Generic.List[object]]::new()
$script:ActivityPath = Join-Path $script:AppRoot 'activity.json'
$script:SnapshotsPath = Join-Path $script:AppRoot 'snapshots.json'
$script:FolderHistoryPath = Join-Path $script:AppRoot 'folder-history.json'
$script:FolderHistoryRows = [System.Collections.Generic.List[object]]::new()
$script:DriveHistoryPath = Join-Path $script:AppRoot 'drive-history.json'
$script:SettingsPath = Join-Path $script:AppRoot 'settings.json'
$script:LastScanFolder = ''
$script:ExcludedFolders = [System.Collections.Generic.List[string]]::new()
$script:KeepPaths = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$script:ReviewDays = 90
$script:PreferencesLoaded = $false
$script:ActivityFilterChanged = $null
$script:ScanTimer = $null
$script:LoadingAutoStart = $false
$script:DuplicateJob = $null
$script:DriveSamples = [System.Collections.Generic.List[object]]::new()
$script:DriveTimer = $null
$script:TreemapRects = @()
$script:TreemapItems = @()
$script:EventQueue = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()
$script:CommonWatchers = [System.Collections.Generic.List[object]]::new()
$script:ActivityDirty = $false
$script:LastActivityFlush = [datetime]::Now
$script:EventTimer = $null
$script:ScanWorker = $null
$script:ScanPowerShell = $null
$script:ScanRunspace = $null
$script:ScanAsync = $null
$script:ScanCancellation = $null
$script:Theme = @{
    Background = [System.Drawing.Color]::FromArgb(16, 20, 29)
    Panel      = [System.Drawing.Color]::FromArgb(25, 31, 43)
    Panel2     = [System.Drawing.Color]::FromArgb(32, 40, 54)
    Foreground = [System.Drawing.Color]::FromArgb(238, 242, 248)
    Muted      = [System.Drawing.Color]::FromArgb(153, 165, 183)
    Accent     = [System.Drawing.Color]::FromArgb(111, 155, 255)
    Green      = [System.Drawing.Color]::FromArgb(112, 214, 167)
    Amber      = [System.Drawing.Color]::FromArgb(255, 198, 108)
    Border     = [System.Drawing.Color]::FromArgb(49, 59, 77)
}

function Ensure-AppDataFolder {
    if (-not (Test-Path -LiteralPath $script:AppRoot -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $script:AppRoot -Force -ErrorAction Stop)
    }
}

function Import-LegacyAppData {
    if (-not (Test-Path -LiteralPath $script:LegacyAppRoot -PathType Container)) { return }
    Ensure-AppDataFolder
    foreach ($name in @('downloads.json','activity.json','snapshots.json','folder-history.json','drive-history.json','settings.json')) {
        $oldPath = Join-Path $script:LegacyAppRoot $name
        $newPath = Join-Path $script:AppRoot $name
        if ((Test-Path -LiteralPath $oldPath -PathType Leaf) -and -not (Test-Path -LiteralPath $newPath -PathType Leaf)) {
            try {
                Copy-Item -LiteralPath $oldPath -Destination $newPath -ErrorAction Stop
            } catch {
                $script:PersistenceMessages.Add("Could not import prior ${name}: $($_.Exception.Message)")
            }
        }
    }
}

function Write-AtomicJson([string]$Path, [object]$Data) {
    Ensure-AppDataFolder
    $tempPath = $Path + '.tmp'
    $json = ConvertTo-Json -InputObject $Data -Depth 6
    try {
        [System.IO.File]::WriteAllText($tempPath, $json, [System.Text.UTF8Encoding]::new($false))
        if (Test-Path -LiteralPath $Path -PathType Leaf) {
            try { [System.IO.File]::Replace($tempPath, $Path, $null) }
            catch { Move-Item -LiteralPath $tempPath -Destination $Path -Force -ErrorAction Stop }
        } else {
            [System.IO.File]::Move($tempPath, $Path)
        }
        if ($script:PersistenceStatus -and -not $script:PersistenceStatus.IsDisposed) {
            $script:PersistenceStatus.ForeColor = $script:Theme.Muted
            $script:PersistenceStatus.Text = 'History saves in storage-tracker-data.'
        }
    } catch {
        Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
        if ($script:PersistenceStatus -and -not $script:PersistenceStatus.IsDisposed) {
            $script:PersistenceStatus.ForeColor = $script:Theme.Amber
            $script:PersistenceStatus.Text = 'Could not save history: ' + $_.Exception.Message
        }
        throw
    }
}

function Save-JsonHistory([string]$Path, [object]$Data) {
    try { Write-AtomicJson $Path @($Data) }
    catch {
        $message = 'Could not save ' + [System.IO.Path]::GetFileName($Path) + ': ' + $_.Exception.Message
        $script:PersistenceMessages.Add($message)
        if ($script:PersistenceStatus -and -not $script:PersistenceStatus.IsDisposed) {
            $script:PersistenceStatus.ForeColor = $script:Theme.Amber
            $script:PersistenceStatus.Text = $message
        }
    }
}

function Read-JsonHistory([string]$Path, [string]$Name) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
        $parsed = ConvertFrom-Json -InputObject $raw -ErrorAction Stop
        return @($parsed)
    } catch {
        $script:PersistenceMessages.Add("Could not read $Name; its file is left in place: $($_.Exception.Message)")
        return @()
    }
}

function Format-Bytes([long]$Bytes) {
    $units = @('B', 'KB', 'MB', 'GB', 'TB', 'PB')
    $value = [double]$Bytes
    $unitIndex = 0
    while ($value -ge 1024 -and $unitIndex -lt ($units.Count - 1)) {
        $value = $value / 1024
        $unitIndex++
    }
    if ($unitIndex -eq 0) { return ('{0:N0} {1}' -f $value, $units[$unitIndex]) }
    return ('{0:N2} {1}' -f $value, $units[$unitIndex])
}

function New-Label([string]$Text, [int]$Size = 10, [bool]$Bold = $false, [System.Drawing.Color]$Color = $script:Theme.Foreground) {
    $label = [System.Windows.Forms.Label]::new()
    $label.Text = $Text
    $label.ForeColor = $Color
    $label.Font = [System.Drawing.Font]::new('Segoe UI', $Size, $(if ($Bold) { [System.Drawing.FontStyle]::Bold } else { [System.Drawing.FontStyle]::Regular }))
    $label.AutoSize = $true
    return $label
}

function New-Button([string]$Text, [bool]$Primary = $false) {
    $button = [System.Windows.Forms.Button]::new()
    $button.Text = $Text
    $button.AutoSize = $true
    $button.FlatStyle = 'Flat'
    $button.FlatAppearance.BorderSize = 1
    $button.FlatAppearance.BorderColor = $script:Theme.Border
    $button.BackColor = $(if ($Primary) { $script:Theme.Accent } else { $script:Theme.Panel2 })
    $button.ForeColor = $(if ($Primary) { [System.Drawing.Color]::FromArgb(13, 20, 34) } else { $script:Theme.Foreground })
    $button.Font = [System.Drawing.Font]::new('Segoe UI Semibold', 9)
    $button.Padding = [System.Windows.Forms.Padding]::new(10, 6, 10, 6)
    $button.Cursor = [System.Windows.Forms.Cursors]::Hand
    return $button
}

function New-Grid([string[]]$Columns) {
    $grid = [System.Windows.Forms.DataGridView]::new()
    $grid.Dock = 'Fill'
    $grid.BackgroundColor = $script:Theme.Panel
    $grid.BorderStyle = 'None'
    $grid.EnableHeadersVisualStyles = $false
    $grid.ColumnHeadersDefaultCellStyle.BackColor = $script:Theme.Panel2
    $grid.ColumnHeadersDefaultCellStyle.ForeColor = $script:Theme.Muted
    $grid.ColumnHeadersDefaultCellStyle.Font = [System.Drawing.Font]::new('Segoe UI Semibold', 9)
    $grid.DefaultCellStyle.BackColor = $script:Theme.Panel
    $grid.DefaultCellStyle.ForeColor = $script:Theme.Foreground
    $grid.DefaultCellStyle.SelectionBackColor = [System.Drawing.Color]::FromArgb(49, 67, 99)
    $grid.DefaultCellStyle.SelectionForeColor = $script:Theme.Foreground
    $grid.DefaultCellStyle.Font = [System.Drawing.Font]::new('Segoe UI', 9)
    $grid.GridColor = $script:Theme.Border
    $grid.RowHeadersVisible = $false
    $grid.AllowUserToAddRows = $false
    $grid.AllowUserToDeleteRows = $false
    $grid.ReadOnly = $true
    $grid.SelectionMode = 'FullRowSelect'
    $grid.AutoSizeColumnsMode = 'Fill'
    foreach ($column in $Columns) { [void]$grid.Columns.Add($column, $column) }
    return $grid
}

function Get-DownloadHistory {
    Ensure-AppDataFolder
    foreach ($entry in (Read-JsonHistory $script:HistoryPath 'download history')) { $script:DownloadRows.Add($entry) }
}

function Save-DownloadHistory {
    Save-JsonHistory $script:HistoryPath @($script:DownloadRows | Select-Object -First 1000)
}

function Load-TrackingHistory {
    Ensure-AppDataFolder
    foreach ($row in (Read-JsonHistory $script:ActivityPath 'activity history')) { $script:ActivityRows.Add($row) }
    foreach ($row in (Read-JsonHistory $script:SnapshotsPath 'scan history')) { $script:SnapshotRows.Add($row) }
    foreach ($row in (Read-JsonHistory $script:FolderHistoryPath 'folder history')) { $script:FolderHistoryRows.Add($row) }
    foreach ($row in (Read-JsonHistory $script:DriveHistoryPath 'drive-space history')) { $script:DriveSamples.Add($row) }
}

function Save-DriveHistory {
    Save-JsonHistory $script:DriveHistoryPath @($script:DriveSamples | Select-Object -First 20000)
}

function Save-FolderHistory {
    Save-JsonHistory $script:FolderHistoryPath @($script:FolderHistoryRows | Select-Object -First 20000)
}

function Load-AppSettings {
    try {
        if (Test-Path $script:SettingsPath) {
            $settings = Get-Content -LiteralPath $script:SettingsPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            $script:LastScanFolder = [string]$settings.LastScanFolder
            foreach ($path in @($settings.ExcludedFolders)) { if ($path -and -not $script:ExcludedFolders.Contains([string]$path)) { $script:ExcludedFolders.Add([string]$path) } }
            foreach ($path in @($settings.KeepPaths)) { if ($path) { [void]$script:KeepPaths.Add([string]$path) } }
            if ([int]$settings.ReviewDays -in @(30,90,180,365)) { $script:ReviewDays = [int]$settings.ReviewDays }
            return [int]$settings.ScanIntervalMinutes
        }
    } catch { $script:PersistenceMessages.Add("Could not read app settings: $($_.Exception.Message)") }
    return 0
}

function Save-AppSettings {
    if (-not (Test-Path $script:AppRoot)) { [void](New-Item -ItemType Directory -Path $script:AppRoot -Force) }
    $interval = 0
    if ($script:ScanSchedule -and $script:ScanSchedule.SelectedItem) { $interval = [int]$script:ScanSchedule.SelectedItem.Value }
    try { Write-AtomicJson $script:SettingsPath ([pscustomobject]@{ LastScanFolder = $script:LastScanFolder; ScanIntervalMinutes = $interval; ExcludedFolders = @($script:ExcludedFolders | ForEach-Object { $_ }); KeepPaths = @($script:KeepPaths | ForEach-Object { $_ }); ReviewDays = $script:ReviewDays }) }
    catch {
        $message = 'Could not save app settings: ' + $_.Exception.Message
        $script:PersistenceMessages.Add($message)
        if ($script:PersistenceStatus -and -not $script:PersistenceStatus.IsDisposed) {
            $script:PersistenceStatus.ForeColor = $script:Theme.Amber
            $script:PersistenceStatus.Text = $message
        }
    }
}

function Update-ScanSchedule {
    Save-AppSettings
    $interval = if ($script:ScanSchedule -and $script:ScanSchedule.SelectedItem) { [int]$script:ScanSchedule.SelectedItem.Value } else { 0 }
    if ($interval -le 0) {
        if ($script:ScanTimer) { $script:ScanTimer.Stop() }
        return
    }
    if (-not $script:ScanTimer) {
        $script:ScanTimer = [System.Windows.Forms.Timer]::new()
        $script:ScanTimer.add_Tick({ if ($script:LastScanFolder -and (Test-Path -LiteralPath $script:LastScanFolder -PathType Container)) { Start-Scan $script:LastScanFolder } })
    }
    $script:ScanTimer.Interval = $interval * 60000
    $script:ScanTimer.Start()
}

function Get-StartupShortcutPath {
    return Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup\Storage Tracker.lnk'
}

function Set-AutoStart([bool]$Enabled) {
    $shortcutPath = Get-StartupShortcutPath
    if ($Enabled) {
        $shell = New-Object -ComObject WScript.Shell
        $shortcut = $shell.CreateShortcut($shortcutPath)
        $shortcut.TargetPath = Join-Path $PSScriptRoot 'Start Storage Tracker.cmd'
        $shortcut.WorkingDirectory = $PSScriptRoot
        $shortcut.Description = 'Start Storage Tracker so it can record drive space at sign-in'
        $shortcut.Save()
    } elseif (Test-Path -LiteralPath $shortcutPath) {
        Remove-Item -LiteralPath $shortcutPath -Force
    }
}

function Update-DriveHistoryGrid {
    if (-not $script:DriveHistoryGrid) { return }
    $script:DriveHistoryGrid.Rows.Clear()
    foreach ($sample in $script:DriveSamples) {
        $index = $script:DriveHistoryGrid.Rows.Add($sample.Time, $sample.Drive, (Format-Bytes ([long]$sample.Free)), (Format-Bytes ([long]$sample.Used)), (Format-Delta ([long]$sample.FreeDelta)), $sample.Cause)
        $script:DriveHistoryGrid.Rows[$index].Tag = $sample
    }
}

function Get-DriveChangeExplanation([string]$Root, [datetime]$Since, [datetime]$Until, [long]$FreeDelta) {
    if ($FreeDelta -eq 0) { return [pscustomobject]@{ Summary = 'Free space unchanged since the previous reading.'; Evidence = @(); ObservedUsedDelta = 0; UnexplainedUsedDelta = 0 } }
    $wantedSign = if ($FreeDelta -lt 0) { 1 } else { -1 }
    $byPath = @{}
    foreach ($row in $script:ActivityRows) {
        if ($row.Event -notin @('Created','Changed','Deleted','Renamed','Downloaded')) { continue }
        $time = [datetime]::MinValue
        if (-not [datetime]::TryParse([string]$row.Time, [ref]$time) -or $time -le $Since -or $time -gt $Until) { continue }
        $path = [string]$row.Path
        if (-not $path.StartsWith($Root, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        if (-not $byPath.ContainsKey($path)) {
            $byPath[$path] = [pscustomobject]@{ Path = $path; Bytes = [long]0; Time = $row.Time; Event = $row.Event }
        }
        $byPath[$path].Bytes += [long]$row.Bytes
    }
    $evidence = @($byPath.Values | Where-Object { ([math]::Sign([long]$_.Bytes)) -eq $wantedSign } | Sort-Object { [math]::Abs([double]$_.Bytes) } -Descending | Select-Object -First 5)
    $observed = [long]0
    foreach ($entry in $byPath.Values) { $observed += [long]$entry.Bytes }
    $unexplained = -$FreeDelta - $observed
    if ($evidence.Count -eq 0) {
        $evidence = @($script:ActivityRows | Where-Object {
            $time = [datetime]::MinValue
            $_.Event -eq 'Folder growth' -and [datetime]::TryParse([string]$_.Time, [ref]$time) -and $time -gt $Since -and $time -le $Until -and ([string]$_.Path).StartsWith($Root, [System.StringComparison]::OrdinalIgnoreCase) -and ([math]::Sign([long]$_.Bytes)) -eq $wantedSign
        } | Sort-Object { [math]::Abs([double]$_.Bytes) } -Descending | Select-Object -First 5)
        if ($evidence.Count -gt 0) {
            return [pscustomobject]@{ Summary = 'Possible folder change from a scan comparison: ' + $evidence[0].Path + ' (' + (Format-Delta ([long]$evidence[0].Bytes)) + ')'; Evidence = $evidence; ObservedUsedDelta = $observed; UnexplainedUsedDelta = $unexplained }
        }
        return [pscustomobject]@{ Summary = 'Source unknown. No matching change was observed in watched folders.'; Evidence = @(); ObservedUsedDelta = $observed; UnexplainedUsedDelta = $unexplained }
    }
    $summary = 'Possible: ' + $evidence[0].Path + ' (' + (Format-Delta ([long]$evidence[0].Bytes)) + ')'
    if ($evidence.Count -gt 1) { $summary += ' and ' + ($evidence.Count - 1) + ' other candidate(s)' }
    return [pscustomobject]@{ Summary = $summary; Evidence = $evidence; ObservedUsedDelta = $observed; UnexplainedUsedDelta = $unexplained }
}

function Show-DriveChangeDetails($Sample) {
    if (-not $Sample) { return }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('Drive ' + $Sample.Drive + ' at ' + $Sample.Time)
    $lines.Add('Change in free space: ' + (Format-Delta ([long]$Sample.FreeDelta)))
    $lines.Add([string]$Sample.Cause)
    if ($null -ne $Sample.PSObject.Properties['UnexplainedUsedDelta']) {
        $lines.Add('Estimated observed file change: ' + (Format-Delta ([long]$Sample.ObservedUsedDelta)))
        $lines.Add('Difference not accounted for by observed files: ' + (Format-Delta ([long]$Sample.UnexplainedUsedDelta)))
    }
    foreach ($item in @($Sample.Evidence)) {
        if (-not $item) { continue }
        $lines.Add('')
        $lines.Add(([string]$item.Event) + '  ' + (Format-Delta ([long]$item.Bytes)) + '  ' + ([string]$item.Time))
        $lines.Add([string]$item.Path)
        $ownerHint = Get-StorageFolderHint ([string]$item.Path)
        if ($ownerHint) { $lines.Add('Possible app folder: ' + $ownerHint) }
    }
    $lines.Add('')
    $lines.Add('These are possible matches from observed activity. Other changes may have happened outside watched folders.')
    [System.Windows.Forms.MessageBox]::Show(($lines -join [Environment]::NewLine), 'Storage change details') | Out-Null
}

function Get-StorageFolderHint([string]$Path) {
    foreach ($root in @($env:LOCALAPPDATA, $env:APPDATA, $env:ProgramData)) {
        if (-not $root) { continue }
        $prefix = $root.TrimEnd('\') + '\'
        if ($Path.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) {
            $parts = @($Path.Substring($prefix.Length).Split('\'))
            if ($parts.Count -gt 1) { return (($parts | Select-Object -First ([math]::Min(2, $parts.Count - 1))) -join '\') }
        }
    }
    return ''
}

function Sample-DriveSpace {
    $now = Get-Date
    foreach ($drive in [System.IO.DriveInfo]::GetDrives()) {
        if (-not $drive.IsReady -or $drive.DriveType -eq [System.IO.DriveType]::CDRom) { continue }
        try {
            $root = $drive.RootDirectory.FullName
            $previous = @($script:DriveSamples | Where-Object { $_.Root -eq $root } | Select-Object -First 1)
            $free = [long]$drive.AvailableFreeSpace
            $total = [long]$drive.TotalSize
            if ($previous.Count -gt 0) {
                $sameDay = ([datetime]$previous[0].Time).Date -eq $now.Date
                $sameFree = [long]$previous[0].Free -eq $free
                if ($sameDay -and $sameFree) { continue }
                $delta = $free - [long]$previous[0].Free
                $previousTime = [datetime]$previous[0].Time
            } else {
                $delta = [long]0
                $previousTime = $now.AddDays(-1)
            }
            $explanation = if ($previous.Count -gt 0) { Get-DriveChangeExplanation $root $previousTime $now $delta } else { [pscustomobject]@{ Summary = 'First free-space reading for this drive.'; Evidence = @() } }
            $sample = [pscustomobject]@{
                Time = $now.ToString('yyyy-MM-dd HH:mm:ss')
                Root = $root
                Drive = ($drive.Name + ' ' + $drive.VolumeLabel).Trim()
                Type = [string]$drive.DriveType
                Free = $free
                Used = $total - $free
                Total = $total
                FreeDelta = [long]$delta
                Cause = $explanation.Summary
                Evidence = @($explanation.Evidence)
                ObservedUsedDelta = $explanation.ObservedUsedDelta
                UnexplainedUsedDelta = $explanation.UnexplainedUsedDelta
            }
            $script:DriveSamples.Insert(0, $sample)
        } catch { }
    }
    while ($script:DriveSamples.Count -gt 20000) { $script:DriveSamples.RemoveAt($script:DriveSamples.Count - 1) }
    Save-DriveHistory
    if ($script:DriveChoice) {
        foreach ($drive in [System.IO.DriveInfo]::GetDrives() | Where-Object { $_.IsReady -and $_.DriveType -ne [System.IO.DriveType]::CDRom }) {
            $root = $drive.RootDirectory.FullName
            if (-not $script:DriveChoice.Items.Contains($root)) { [void]$script:DriveChoice.Items.Add($root) }
        }
        if ($script:DriveChoice.Items.Count -gt 0 -and $script:DriveChoice.SelectedIndex -lt 0) { $script:DriveChoice.SelectedIndex = 0 }
    }
    $lowDrives = @([System.IO.DriveInfo]::GetDrives() | Where-Object { $_.IsReady -and $_.TotalSize -gt 0 -and (($_.AvailableFreeSpace / [double]$_.TotalSize) -lt 0.1) })
    if ($script:SpaceWarningLabel) {
        if ($lowDrives.Count -gt 0) {
            $script:SpaceWarningLabel.ForeColor = $script:Theme.Amber
            $script:SpaceWarningLabel.Text = 'Low free space: ' + (($lowDrives | ForEach-Object { $_.Name + ' (' + (Format-Bytes $_.AvailableFreeSpace) + ' free)' }) -join '  ·  ')
        } else {
            $script:SpaceWarningLabel.ForeColor = $script:Theme.Green
            $script:SpaceWarningLabel.Text = 'Drive space looks healthy'
        }
    }
    Update-DriveHistoryGrid
    if ($script:DriveChart) { $script:DriveChart.Invalidate() }
}

function Save-TrackingHistory {
    Save-JsonHistory $script:ActivityPath @($script:ActivityRows | Select-Object -First 10000)
    Save-JsonHistory $script:SnapshotsPath @($script:SnapshotRows | Select-Object -First 2000)
}

function Format-Delta([long]$Bytes) {
    if ($Bytes -gt 0) { return '+' + (Format-Bytes $Bytes) }
    if ($Bytes -lt 0) { return '−' + (Format-Bytes ([math]::Abs($Bytes))) }
    return '0 B'
}

function Get-FileCategory([string]$Path) {
    $extension = [System.IO.Path]::GetExtension($Path).ToLowerInvariant()
    if ($extension -in @('.png','.jpg','.jpeg','.gif','.bmp','.webp','.heic','.tif','.tiff','.svg')) { return 'Image' }
    if ($extension -in @('.mp4','.mov','.mkv','.avi','.webm','.wmv','.m4v')) { return 'Video' }
    if ($extension -in @('.mp3','.wav','.flac','.aac','.m4a','.ogg','.wma')) { return 'Audio' }
    if ($extension -in @('.pdf','.doc','.docx','.xls','.xlsx','.ppt','.pptx','.txt','.rtf','.csv')) { return 'Document' }
    if ($extension -in @('.zip','.7z','.rar','.tar','.gz','.bz2','.xz')) { return 'Archive' }
    if ($extension -in @('.exe','.msi','.msix','.appx','.iso')) { return 'Installer' }
    if (-not $extension) { return 'No extension' }
    return 'Other'
}

function Export-GridCsv($Grid) {
    $dialog = [System.Windows.Forms.SaveFileDialog]::new()
    $dialog.Filter = 'CSV files (*.csv)|*.csv'
    $dialog.FileName = 'storage-report.csv'
    if ($dialog.ShowDialog($script:Form) -ne [System.Windows.Forms.DialogResult]::OK) { return }
    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($gridRow in $Grid.Rows) {
        if ($gridRow.IsNewRow -or -not $gridRow.Visible) { continue }
        $record = [ordered]@{}
        for ($i = 0; $i -lt $Grid.Columns.Count; $i++) { $record[[string]$Grid.Columns[$i].HeaderText] = $gridRow.Cells[$i].Value }
        $rows.Add([pscustomobject]$record)
    }
    $rows | Export-Csv -LiteralPath $dialog.FileName -NoTypeInformation -Encoding UTF8
}

function Start-DuplicateScan {
    if ($script:DuplicateJob) { return }
    $candidates = @($script:TopScanFiles | Group-Object Size | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Group })
    if ($candidates.Count -lt 2) {
        $script:DuplicateStatus.Text = 'No same-size candidates among the 300 largest files.'
        return
    }
    $script:DuplicateStatus.Text = "Checking $($candidates.Count) same-size candidates with SHA-256…"
    $script:DuplicateGrid.Rows.Clear()
    $script:DuplicateJob = Start-Job -ScriptBlock {
        param($files)
        foreach ($candidate in $files) {
            try {
                $hash = (Get-FileHash -LiteralPath $candidate.Path -Algorithm SHA256 -ErrorAction Stop).Hash
                [pscustomobject]@{ Hash = $hash; Name = $candidate.Name; Size = [long]$candidate.Size; Path = $candidate.Path }
            } catch { }
        }
    } -ArgumentList (,$candidates)
    $script:CancelDuplicateButton.Enabled = $true
    $script:DuplicateButton.Enabled = $false
    $tabs.SelectedTab = $duplicatesTab
}

function Add-ActivityRow([string]$Kind, [string]$Path, [long]$Delta, [string]$Note = '') {
    $row = [pscustomobject]@{ Time = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); Event = $Kind; Change = (Format-Delta $Delta); Bytes = $Delta; Path = $Path; Note = $Note }
    $script:ActivityRows.Insert(0, $row)
    while ($script:ActivityRows.Count -gt 10000) { $script:ActivityRows.RemoveAt($script:ActivityRows.Count - 1) }
    $script:ActivityDirty = $true
}

function Add-ActivityRecord([string]$Path, [string]$Kind, [string]$OldPath = '') {
    if ($Path.StartsWith(($script:AppRoot.TrimEnd('\') + '\'), [System.StringComparison]::OrdinalIgnoreCase)) { return }
    foreach ($excludedPath in $script:ExcludedFolders) {
        $normalized = ([string]$excludedPath).TrimEnd('\')
        if ($Path.Equals($normalized, [System.StringComparison]::OrdinalIgnoreCase) -or $Path.StartsWith(($normalized + '\'), [System.StringComparison]::OrdinalIgnoreCase)) { return }
    }
    $previous = [long]0
    $knownPrevious = $false
    if ($Kind -eq 'Renamed' -and $OldPath -and $script:FolderIndex.ContainsKey($OldPath)) { $previous = [long]$script:FolderIndex[$OldPath]; $knownPrevious = $true }
    elseif ($script:FolderIndex.ContainsKey($Path)) { $previous = [long]$script:FolderIndex[$Path]; $knownPrevious = $true }
    $current = [long]0
    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        try { $current = [long](Get-Item -LiteralPath $Path -ErrorAction Stop).Length } catch { }
    }
    if ($Kind -eq 'Deleted') { $script:FolderIndex.Remove($Path) | Out-Null }
    elseif ($Kind -eq 'Renamed') { $script:FolderIndex.Remove($OldPath) | Out-Null; $script:FolderIndex[$Path] = $current }
    else { $script:FolderIndex[$Path] = $current }
    $delta = if (-not $knownPrevious -and $Kind -ne 'Created') { [long]0 } else { $current - $previous }
    if (-not $knownPrevious -and $Kind -eq 'Changed') { return }
    if ($Kind -eq 'Changed' -and $delta -eq 0) { return }
    $note = if (-not $knownPrevious -and $Kind -ne 'Created') { 'Previous size was not recorded' } elseif ($Kind -eq 'Changed') { 'File size changed while watched' } elseif ($Kind -eq 'Created') { 'New file observed in watched folder' } elseif ($Kind -eq 'Deleted') { 'File removed from watched folder' } else { 'File renamed or moved within watched folder' }
    Add-ActivityRow $Kind $Path $delta $note
}

function Test-CommonWatchCoverage([string]$Path) {
    foreach ($entry in $script:CommonWatchers) {
        $root = ([string]$entry.Root).TrimEnd('\')
        if ($Path.Equals($root, [System.StringComparison]::OrdinalIgnoreCase) -or $Path.StartsWith(($root + '\'), [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Start-CommonFolderWatchers {
    $roots = @(
        (Join-Path $env:USERPROFILE 'Downloads'),
        [Environment]::GetFolderPath('Desktop'),
        [Environment]::GetFolderPath('MyDocuments'),
        $env:LOCALAPPDATA,
        $env:APPDATA
    )
    foreach ($root in $roots | Where-Object { $_ } | Select-Object -Unique) {
        if (-not (Test-Path -LiteralPath $root -PathType Container) -or (Test-CommonWatchCoverage $root)) { continue }
        $watcher = $null
        $ids = [System.Collections.Generic.List[string]]::new()
        try {
            $watcher = [System.IO.FileSystemWatcher]::new($root)
            $watcher.IncludeSubdirectories = $true
            $watcher.NotifyFilter = [System.IO.NotifyFilters]'FileName, Size, LastWrite'
            $watcher.InternalBufferSize = 32768
            foreach ($kind in @('Created','Changed','Deleted','Renamed')) {
                $id = 'StorageTracker.Common.' + [guid]::NewGuid().ToString('N')
                $message = [pscustomobject]@{ Queue = $script:EventQueue; Kind = $kind }
                Register-ObjectEvent -InputObject $watcher -EventName $kind -SourceIdentifier $id -MessageData $message -Action {
                    $eventArgs = $Event.SourceEventArgs
                    $old = if ($Event.MessageData.Kind -eq 'Renamed') { $eventArgs.OldFullPath } else { '' }
                    $Event.MessageData.Queue.Enqueue([pscustomobject]@{ Source = 'Folder'; Kind = $Event.MessageData.Kind; Path = $eventArgs.FullPath; OldPath = $old })
                } | Out-Null
                $ids.Add($id)
            }
            $watcher.EnableRaisingEvents = $true
            $script:CommonWatchers.Add([pscustomobject]@{ Root = $root; Watcher = $watcher; Ids = $ids })
        } catch {
            foreach ($id in $ids) { Unregister-Event -SourceIdentifier $id -ErrorAction SilentlyContinue }
            if ($watcher) { $watcher.Dispose() }
        }
    }
}

function Stop-CommonFolderWatchers {
    foreach ($entry in $script:CommonWatchers) {
        try { $entry.Watcher.EnableRaisingEvents = $false; $entry.Watcher.Dispose() } catch { }
        foreach ($id in $entry.Ids) { Unregister-Event -SourceIdentifier $id -ErrorAction SilentlyContinue }
    }
    $script:CommonWatchers.Clear()
}

function Update-ActivityGrid {
    if (-not $script:ActivityGrid -or $script:ActivityGrid.IsDisposed) { return }
    $script:ActivityGrid.Rows.Clear()
    $query = if ($script:ActivitySearch) { $script:ActivitySearch.Text.Trim() } else { '' }
    $period = if ($script:ActivityPeriod) { [string]$script:ActivityPeriod.SelectedItem } else { 'All time' }
    $cutoff = switch ($period) { 'Today' { (Get-Date).Date }; 'Last 7 days' { (Get-Date).AddDays(-7) }; 'Last 30 days' { (Get-Date).AddDays(-30) }; default { [datetime]::MinValue } }
    $shown = 0
    $script:ActivityGrid.SuspendLayout()
    foreach ($row in $script:ActivityRows) {
        $time = [datetime]::MinValue
        if ($cutoff -gt [datetime]::MinValue -and (-not [datetime]::TryParse([string]$row.Time, [ref]$time) -or $time -lt $cutoff)) { continue }
        if ($query -and (([string]$row.Path + ' ' + $row.Event + ' ' + $row.Note).IndexOf($query, [System.StringComparison]::OrdinalIgnoreCase) -lt 0)) { continue }
        [void]$script:ActivityGrid.Rows.Add($row.Time, $row.Event, $row.Change, $row.Path, $row.Note)
        $shown++
        if ($shown -ge 1000) { break }
    }
    $script:ActivityGrid.ResumeLayout()
    if ($script:ActivityCountLabel) { $script:ActivityCountLabel.Text = "Showing $shown matching entries, up to 1,000 at a time." }
}

function Get-ReviewReason($File) {
    $date = [datetime]::MinValue
    $old = [datetime]::TryParse([string]$File.Modified, [ref]$date) -and $date -lt (Get-Date).AddDays(-$script:ReviewDays)
    $extension = [System.IO.Path]::GetExtension([string]$File.Path).ToLowerInvariant()
    $downloads = (Join-Path $env:USERPROFILE 'Downloads').TrimEnd('\') + '\'
    if ($old -and ([string]$File.Path).StartsWith($downloads, [System.StringComparison]::OrdinalIgnoreCase)) { return 'Older download. Check whether you still need it.' }
    if ($old -and $extension -in @('.exe','.msi','.msix','.appx','.iso')) { return 'Older installer. Check whether setup is still needed.' }
    if ($extension -in @('.tmp','.temp','.bak')) { return 'Temporary or backup file. Verify its purpose first.' }
    return 'Large file. Review its purpose before deciding.'
}

function Update-ReviewGrid {
    if (-not $script:ReviewGrid) { return }
    $script:ReviewGrid.Rows.Clear()
    $mode = [string]$script:ReviewMode.SelectedItem
    $files = @($script:TopScanFiles)
    if ($mode -eq 'Kept paths') {
        foreach ($path in $script:KeepPaths) {
            $item = Get-Item -LiteralPath $path -ErrorAction SilentlyContinue
            if ($item -and -not $item.PSIsContainer) {
                [void]$script:ReviewGrid.Rows.Add($item.Name, (Format-Bytes $item.Length), $item.LastWriteTime.ToString('yyyy-MM-dd'), 'Marked to keep', $item.FullName)
            } else { [void]$script:ReviewGrid.Rows.Add([System.IO.Path]::GetFileName($path), 'Unavailable', '', 'Marked to keep', $path) }
        }
        return
    }
    foreach ($file in $files) {
        if ($script:KeepPaths.Contains([string]$file.Path)) { continue }
        $reason = Get-ReviewReason $file
        if ($mode -eq 'Suggestions' -and $reason.StartsWith('Large file.')) { continue }
        [void]$script:ReviewGrid.Rows.Add($file.Name, (Format-Bytes ([long]$file.Size)), $file.Modified, $reason, $file.Path)
    }
}

function Update-ScanComparisonChoices {
    if (-not $script:CompareRoot) { return }
    $selected = [string]$script:CompareRoot.SelectedItem
    $roots = @($script:SnapshotRows | ForEach-Object { [string]$_.Root } | Where-Object { $_ } | Select-Object -Unique)
    $script:CompareRoot.Items.Clear()
    foreach ($root in $roots) { [void]$script:CompareRoot.Items.Add($root) }
    if ($selected -and $script:CompareRoot.Items.Contains($selected)) { $script:CompareRoot.SelectedItem = $selected }
    elseif ($script:CompareRoot.Items.Count -gt 0) { $script:CompareRoot.SelectedIndex = 0 }
}

function Update-ComparisonDates {
    if (-not $script:CompareEarlier -or -not $script:CompareLater) { return }
    $root = [string]$script:CompareRoot.SelectedItem
    $script:CompareEarlier.Items.Clear(); $script:CompareLater.Items.Clear()
    $rows = @($script:SnapshotRows | Where-Object { $_.Root -eq $root } | Sort-Object Time)
    foreach ($row in $rows) {
        $choice = [pscustomobject]@{ Label = ([string]$row.Time + '  ' + (Format-Bytes ([long]$row.Bytes))); Snapshot = $row }
        [void]$script:CompareEarlier.Items.Add($choice); [void]$script:CompareLater.Items.Add($choice)
    }
    if ($rows.Count -gt 0) { $script:CompareEarlier.SelectedIndex = 0; $script:CompareLater.SelectedIndex = $rows.Count - 1 }
}

function Show-ScanComparison {
    $a = $script:CompareEarlier.SelectedItem
    $b = $script:CompareLater.SelectedItem
    $script:CompareGrid.Rows.Clear()
    if (-not $a -or -not $b -or [string]$a.Snapshot.Time -ge [string]$b.Snapshot.Time) {
        $script:CompareStatus.Text = 'Choose two different scans, with the earlier scan first.'
        return
    }
    $before = $a.Snapshot; $after = $b.Snapshot
    $script:CompareStatus.Text = 'Folder total changed by ' + (Format-Delta ([long]$after.Bytes - [long]$before.Bytes)) + '. Rows compare folders present in both scans and may overlap.'
    $oldFolders = @{}
    foreach ($folder in @($before.Folders)) { if ($folder) { $oldFolders[[string]$folder.Path] = [long]$folder.Bytes } }
    $changes = @(foreach ($folder in @($after.Folders)) {
        if ($folder -and $oldFolders.ContainsKey([string]$folder.Path)) {
            $old = [long]$oldFolders[[string]$folder.Path]; $new = [long]$folder.Bytes
            if ($new -ne $old) { [pscustomobject]@{ Path = $folder.Path; Before = $old; After = $new; Delta = $new - $old } }
        }
    })
    foreach ($change in $changes | Sort-Object { [math]::Abs([double]$_.Delta) } -Descending) {
        [void]$script:CompareGrid.Rows.Add($change.Path, (Format-Bytes $change.Before), (Format-Bytes $change.After), (Format-Delta $change.Delta))
    }
    if (-not $before.Folders -or -not $after.Folders) { $script:CompareStatus.Text += ' Folder details are available for scans made after this update.' }
}

function Start-FolderWatcher([string]$Folder) {
    if ($script:ChangeWatcher) {
        try { $script:ChangeWatcher.EnableRaisingEvents = $false; $script:ChangeWatcher.Dispose() } catch { }
    }
    foreach ($id in @('StorageTracker.WatchedCreated','StorageTracker.WatchedChanged','StorageTracker.WatchedDeleted','StorageTracker.WatchedRenamed')) {
        Unregister-Event -SourceIdentifier $id -ErrorAction SilentlyContinue
    }
    $script:ChangeWatcher = $null
    if (Test-CommonWatchCoverage $Folder) {
        $script:WatchStatus.Text = 'Watching ' + $Folder + ' through automatic folder monitoring'
        return
    }
    try {
        $script:ChangeWatcher = [System.IO.FileSystemWatcher]::new($Folder)
        $script:ChangeWatcher.IncludeSubdirectories = $true
        $script:ChangeWatcher.NotifyFilter = [System.IO.NotifyFilters]'FileName, DirectoryName, Size, LastWrite'
        $script:ChangeWatcher.InternalBufferSize = 32768
        $source = $script:ChangeWatcher
        $script:ChangeWatcher.EnableRaisingEvents = $true
        Register-ObjectEvent -InputObject $source -EventName Created -SourceIdentifier 'StorageTracker.WatchedCreated' -MessageData $script:EventQueue -Action {
            $eventArgs = $Event.SourceEventArgs
            $Event.MessageData.Enqueue([pscustomobject]@{ Source = 'Folder'; Kind = 'Created'; Path = $eventArgs.FullPath; OldPath = '' })
        } | Out-Null
        Register-ObjectEvent -InputObject $source -EventName Changed -SourceIdentifier 'StorageTracker.WatchedChanged' -MessageData $script:EventQueue -Action {
            $eventArgs = $Event.SourceEventArgs
            $Event.MessageData.Enqueue([pscustomobject]@{ Source = 'Folder'; Kind = 'Changed'; Path = $eventArgs.FullPath; OldPath = '' })
        } | Out-Null
        Register-ObjectEvent -InputObject $source -EventName Deleted -SourceIdentifier 'StorageTracker.WatchedDeleted' -MessageData $script:EventQueue -Action {
            $eventArgs = $Event.SourceEventArgs
            $Event.MessageData.Enqueue([pscustomobject]@{ Source = 'Folder'; Kind = 'Deleted'; Path = $eventArgs.FullPath; OldPath = '' })
        } | Out-Null
        Register-ObjectEvent -InputObject $source -EventName Renamed -SourceIdentifier 'StorageTracker.WatchedRenamed' -MessageData $script:EventQueue -Action {
            $eventArgs = $Event.SourceEventArgs
            $Event.MessageData.Enqueue([pscustomobject]@{ Source = 'Folder'; Kind = 'Renamed'; Path = $eventArgs.FullPath; OldPath = $eventArgs.OldFullPath })
        } | Out-Null
        $script:WatchStatus.Text = 'Watching ' + $Folder + ' and subfolders · active while this app is open'
    } catch {
        $script:WatchStatus.Text = 'Could not watch this folder · the activity log may be incomplete'
    }
}

function Draw-TreemapBranch($Graphics, [object[]]$Items, [System.Drawing.RectangleF]$Bounds, [bool]$Vertical = $true) {
    if ($Items.Count -eq 0 -or $Bounds.Width -lt 1 -or $Bounds.Height -lt 1) { return }
    if ($Items.Count -eq 1) {
        $entry = $Items[0]
        $palette = @(
            [System.Drawing.Color]::FromArgb(82, 130, 220), [System.Drawing.Color]::FromArgb(64, 166, 154),
            [System.Drawing.Color]::FromArgb(151, 111, 204), [System.Drawing.Color]::FromArgb(202, 137, 74),
            [System.Drawing.Color]::FromArgb(72, 145, 189), [System.Drawing.Color]::FromArgb(174, 104, 132)
        )
        $brush = [System.Drawing.SolidBrush]::new($palette[$script:TreemapRects.Count % $palette.Count])
        $Graphics.FillRectangle($brush, $Bounds)
        $brush.Dispose()
        $pen = [System.Drawing.Pen]::new($script:Theme.Background, 2)
        $Graphics.DrawRectangle($pen, $Bounds.X, $Bounds.Y, $Bounds.Width, $Bounds.Height)
        $pen.Dispose()
        $script:TreemapRects += [pscustomobject]@{ Bounds = $Bounds; Item = $entry }
        if ($Bounds.Width -gt 90 -and $Bounds.Height -gt 32) {
            $text = [string]$entry.Name + "`n" + (Format-Bytes ([long]$entry.Size))
            $font = [System.Drawing.Font]::new('Segoe UI', 9, [System.Drawing.FontStyle]::Bold)
            $textBrush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::White)
            $Graphics.DrawString($text, $font, $textBrush, [System.Drawing.RectangleF]::new($Bounds.X + 8, $Bounds.Y + 7, $Bounds.Width - 16, $Bounds.Height - 14))
            $font.Dispose(); $textBrush.Dispose()
        }
        return
    }
    $total = [double](($Items | Measure-Object -Property Size -Sum).Sum)
    if ($total -le 0) { return }
    $half = $total / 2
    $sum = [double]0
    $split = 1
    for ($i = 0; $i -lt ($Items.Count - 1); $i++) {
        $sum += [double]$Items[$i].Size
        $split = $i + 1
        if ($sum -ge $half) { break }
    }
    $leftItems = @($Items[0..($split - 1)])
    $rightItems = @($Items[$split..($Items.Count - 1)])
    $fraction = $sum / $total
    if ($Vertical) {
        $leftWidth = $Bounds.Width * $fraction
        Draw-TreemapBranch $Graphics $leftItems ([System.Drawing.RectangleF]::new($Bounds.X, $Bounds.Y, $leftWidth, $Bounds.Height)) (-not $Vertical)
        Draw-TreemapBranch $Graphics $rightItems ([System.Drawing.RectangleF]::new($Bounds.X + $leftWidth, $Bounds.Y, $Bounds.Width - $leftWidth, $Bounds.Height)) (-not $Vertical)
    } else {
        $topHeight = $Bounds.Height * $fraction
        Draw-TreemapBranch $Graphics $leftItems ([System.Drawing.RectangleF]::new($Bounds.X, $Bounds.Y, $Bounds.Width, $topHeight)) (-not $Vertical)
        Draw-TreemapBranch $Graphics $rightItems ([System.Drawing.RectangleF]::new($Bounds.X, $Bounds.Y + $topHeight, $Bounds.Width, $Bounds.Height - $topHeight)) (-not $Vertical)
    }
}

function Update-Treemap([string]$Folder) {
    if (-not $script:FolderSizes.ContainsKey($Folder)) { return }
    $items = [System.Collections.Generic.List[object]]::new()
    $nestedBytes = [long]0
    foreach ($path in $script:FolderSizes.Keys) {
        if ($path -eq $Folder) { continue }
        if ([System.IO.Path]::GetDirectoryName($path).TrimEnd('\') -eq $Folder.TrimEnd('\')) {
            $size = [long]$script:FolderSizes[$path]
            $nestedBytes += $size
            $items.Add([pscustomobject]@{ Name = [System.IO.Path]::GetFileName($path); Size = $size; Path = $path; Kind = 'Folder' })
        }
    }
    $directBytes = [math]::Max(0, ([long]$script:FolderSizes[$Folder] - $nestedBytes))
    $listedFileBytes = [long]0
    foreach ($file in $script:TopScanFiles) {
        if ([System.IO.Path]::GetDirectoryName($file.Path).TrimEnd('\') -eq $Folder.TrimEnd('\')) {
            $listedFileBytes += [long]$file.Size
            $items.Add([pscustomobject]@{ Name = $file.Name; Size = [long]$file.Size; Path = $file.Path; Kind = 'File' })
        }
    }
    $otherFileBytes = [math]::Max(0, ($directBytes - $listedFileBytes))
    if ($otherFileBytes -gt 0) { $items.Add([pscustomobject]@{ Name = 'Other files in this folder'; Size = $otherFileBytes; Path = $Folder; Kind = 'Other' }) }
    $script:TreemapItems = @($items | Sort-Object Size -Descending)
    $script:TreemapRects = @()
    $script:MapTitle.Text = $Folder + '  ·  ' + (Format-Bytes ([long]$script:FolderSizes[$Folder]))
    $script:TreemapPanel.Invalidate()
}

function Build-FolderTree([string]$Folder) {
    $script:FolderTree.BeginUpdate()
    $script:FolderTree.Nodes.Clear()
    $rootName = [System.IO.Path]::GetFileName($Folder.TrimEnd('\'))
    if (-not $rootName) { $rootName = $Folder }
    $rootNode = [System.Windows.Forms.TreeNode]::new($rootName + '  ·  ' + (Format-Bytes ([long]$script:FolderSizes[$Folder])))
    $rootNode.Tag = $Folder
    $script:FolderTree.Nodes.Add($rootNode)
    $nodes = @{ $Folder = $rootNode }
    $directories = @($script:FolderSizes.Keys | Where-Object { $_ -ne $Folder } | Sort-Object { $_.Length })
    foreach ($path in $directories) {
        $parent = [System.IO.Path]::GetDirectoryName($path)
        if (-not $nodes.ContainsKey($parent)) { continue }
        $name = [System.IO.Path]::GetFileName($path)
        $node = [System.Windows.Forms.TreeNode]::new($name + '  ·  ' + (Format-Bytes ([long]$script:FolderSizes[$path])))
        $node.Tag = $path
        $nodes[$path] = $node
        [void]$nodes[$parent].Nodes.Add($node)
    }
    $rootNode.Expand()
    $script:FolderTree.EndUpdate()
    $script:FolderTree.SelectedNode = $rootNode
}

function Add-DownloadRecord([string]$Path) {
    try {
        if ($Path -match '(?i)\.(crdownload|part|download)$') { return }
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return }
        $file = Get-Item -LiteralPath $Path -ErrorAction Stop
        $existing = @($script:DownloadRows | Where-Object { $_.Path -eq $file.FullName -and $_.Name -eq $file.Name })
        if ($existing.Count -gt 0) { return }
        $script:DownloadRows.Insert(0, [pscustomobject]@{
            Name = $file.Name
            Path = $file.FullName
            Size = [long]$file.Length
            Downloaded = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
            Category = (Get-FileCategory $file.FullName)
        })
        while ($script:DownloadRows.Count -gt 1000) { $script:DownloadRows.RemoveAt($script:DownloadRows.Count - 1) }
        Save-DownloadHistory
        $watchedRoot = if ($script:ChangeWatcher) { [string]$script:ChangeWatcher.Path } else { '' }
        if (-not (Test-CommonWatchCoverage $file.FullName) -and (-not $watchedRoot -or -not $file.FullName.StartsWith(($watchedRoot.TrimEnd('\') + '\'), [System.StringComparison]::OrdinalIgnoreCase))) {
            Add-ActivityRow 'Downloaded' $file.FullName ([long]$file.Length) 'Download observed while the app was open'
        }
        if ($script:DownloadGrid -and -not $script:DownloadGrid.IsDisposed) { Update-DownloadGrid }
        if ($script:DownloadStatus -and -not $script:DownloadStatus.IsDisposed) { $script:DownloadStatus.Text = 'Watching Downloads · just added ' + $file.Name }
    } catch { }
}

function Update-DownloadGrid {
    $script:DownloadGrid.Rows.Clear()
    $records = @($script:DownloadRows)
    $query = if ($script:DownloadSearch) { $script:DownloadSearch.Text.Trim() } else { '' }
    if ($query) { $records = @($records | Where-Object { $_.Name.IndexOf($query, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -or $_.Path.IndexOf($query, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 }) }
    $category = if ($script:DownloadCategoryFilter) { [string]$script:DownloadCategoryFilter.SelectedItem } else { 'All types' }
    if ($category -ne 'All types') {
        $categoryMap = @{ Images='Image'; Videos='Video'; Audio='Audio'; Documents='Document'; Archives='Archive'; Installers='Installer'; Other='Other' }
        $singular = $categoryMap[$category]
        $records = @($records | Where-Object { (Get-FileCategory $_.Path) -eq $singular })
    }
    $dateFilter = if ($script:DownloadDateFilter) { [string]$script:DownloadDateFilter.SelectedItem } else { 'Any time' }
    if ($dateFilter -ne 'Any time') {
        $cutoff = if ($dateFilter -eq 'Today') { (Get-Date).Date } else { (Get-Date).AddDays(-7) }
        if ($dateFilter -eq 'Older than 7 days') { $records = @($records | Where-Object { ([datetime]$_.Downloaded) -lt $cutoff }) }
        else { $records = @($records | Where-Object { ([datetime]$_.Downloaded) -ge $cutoff }) }
    }
    foreach ($entry in $records) {
        [void]$script:DownloadGrid.Rows.Add($entry.Name, (Format-Bytes ([long]$entry.Size)), (Get-FileCategory $entry.Path), $entry.Downloaded, $entry.Path)
    }
}

function Start-DownloadWatcher {
    $downloadPath = Join-Path $env:USERPROFILE 'Downloads'
    if (-not (Test-Path -LiteralPath $downloadPath)) {
        $script:DownloadStatus.Text = 'Downloads folder not found · choose it to enable tracking'
        return
    }
    try {
        $script:Watcher = [System.IO.FileSystemWatcher]::new($downloadPath)
        $script:Watcher.IncludeSubdirectories = $false
        $script:Watcher.NotifyFilter = [System.IO.NotifyFilters]'FileName, Size, LastWrite'
        $script:Watcher.EnableRaisingEvents = $true
        $eventAction = {
            $path = $Event.SourceEventArgs.FullPath
            Start-Sleep -Milliseconds 900
            $Event.MessageData.Enqueue([pscustomobject]@{ Source = 'Download'; Kind = 'Created'; Path = $path; OldPath = '' })
        }
        Register-ObjectEvent -InputObject $script:Watcher -EventName Created -SourceIdentifier 'StorageTracker.DownloadCreated' -MessageData $script:EventQueue -Action $eventAction | Out-Null
        Register-ObjectEvent -InputObject $script:Watcher -EventName Renamed -SourceIdentifier 'StorageTracker.DownloadRenamed' -MessageData $script:EventQueue -Action $eventAction | Out-Null
        $script:DownloadStatus.Text = 'Watching Downloads · new files are recorded on this device'
    } catch {
        $script:DownloadStatus.Text = 'Could not start download tracking · check folder access'
    }
}

function Refresh-LargeFilesGrid {
    if (-not $script:LargeFilesGrid) { return }
    $records = @($script:TopScanFiles)
    $query = if ($script:FileSearch) { $script:FileSearch.Text.Trim() } else { '' }
    if ($query) {
        $records = @($records | Where-Object { $_.Name.IndexOf($query, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -or $_.Path.IndexOf($query, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 })
    }
    $categories = @{
        Images = @('.png','.jpg','.jpeg','.gif','.bmp','.webp','.heic','.tif','.tiff','.svg')
        Videos = @('.mp4','.mov','.mkv','.avi','.webm','.wmv','.m4v')
        Audio = @('.mp3','.wav','.flac','.aac','.m4a','.ogg','.wma')
        Documents = @('.pdf','.doc','.docx','.xls','.xlsx','.ppt','.pptx','.txt','.rtf','.csv')
        Archives = @('.zip','.7z','.rar','.tar','.gz','.bz2','.xz')
        Installers = @('.exe','.msi','.msix','.appx','.iso')
        Code = @('.ps1','.py','.js','.ts','.cs','.cpp','.h','.json','.xml','.yaml','.yml')
    }
    $category = if ($script:FileTypeFilter) { [string]$script:FileTypeFilter.SelectedItem } else { 'All types' }
    if ($category -ne 'All types' -and $categories.ContainsKey($category)) {
        $allowed = $categories[$category]
        $records = @($records | Where-Object { $allowed -contains [System.IO.Path]::GetExtension($_.Path).ToLowerInvariant() })
    } elseif ($category -eq 'Other') {
        $knownExtensions = @($categories.Values | ForEach-Object { $_ })
        $records = @($records | Where-Object { $knownExtensions -notcontains [System.IO.Path]::GetExtension($_.Path).ToLowerInvariant() })
    }
    switch ([string]$script:FileSort.SelectedItem) {
        'Name A-Z' { $records = @($records | Sort-Object Name) }
        'Newest first' { $records = @($records | Sort-Object Modified -Descending) }
        'Oldest first' { $records = @($records | Sort-Object Modified) }
        default { $records = @($records | Sort-Object Size -Descending) }
    }
    $script:LargeFilesGrid.Rows.Clear()
    foreach ($file in $records) {
        [void]$script:LargeFilesGrid.Rows.Add($file.Name, (Format-Bytes $file.Size), $file.Modified, $file.Hint, $file.Path)
    }
    if ($script:FileCountLabel) { $script:FileCountLabel.Text = "Showing $($records.Count) of $($script:TopScanFiles.Count) indexed largest files" }
}

function Complete-Scan($Result) {
    $script:ScanButton.Enabled = $true
    $script:ScanProgress.Visible = $false
    $script:CancelScanButton.Visible = $false
    $script:ScanRoot = $Result.Root
    $scanPrefix = ([string]$Result.Root).TrimEnd('\') + '\'
    foreach ($key in @($script:FolderIndex.Keys)) {
        if ([string]$key -and ([string]$key).StartsWith($scanPrefix, [System.StringComparison]::OrdinalIgnoreCase)) { $script:FolderIndex.Remove($key) }
    }
    foreach ($key in $Result.Index.Keys) { $script:FolderIndex[$key] = $Result.Index[$key] }
    $script:FolderSizes = $Result.FolderSizes
    $script:TopScanFiles = @($Result.Files)
    $script:DuplicateButton.Enabled = ($script:TopScanFiles.Count -gt 1)
    $script:DuplicateStatus.Text = 'Ready to check the 300 largest files for exact matches.'
    $script:FileTypeGrid.Rows.Clear()
    foreach ($typeRow in $Result.TypeStats) {
        [void]$script:FileTypeGrid.Rows.Add($typeRow.Extension, $typeRow.Count.ToString('N0'), (Format-Bytes ([long]$typeRow.Bytes)))
    }
    $previousFolders = @{}
    foreach ($old in $script:FolderHistoryRows | Where-Object { $_.Root -eq $Result.Root }) {
        if (-not $previousFolders.ContainsKey([string]$old.Path)) { $previousFolders[[string]$old.Path] = [long]$old.Bytes }
    }
    $folderTime = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    foreach ($folder in $Result.FolderSummary) {
        $folderPath = [string]$folder.Path
        $folderBytes = [long]$folder.Bytes
        if ($previousFolders.ContainsKey($folderPath)) {
            $folderDelta = $folderBytes - [long]$previousFolders[$folderPath]
            if ($folderDelta -ne 0) { Add-ActivityRow 'Folder growth' $folderPath $folderDelta 'Changed since the previous scan of this folder' }
        }
        $script:FolderHistoryRows.Insert(0, [pscustomobject]@{ Time = $folderTime; Root = $Result.Root; Path = $folderPath; Bytes = $folderBytes })
    }
    while ($script:FolderHistoryRows.Count -gt 20000) { $script:FolderHistoryRows.RemoveAt($script:FolderHistoryRows.Count - 1) }
    Save-FolderHistory
    $previousSnapshot = @($script:SnapshotRows | Where-Object { $_.Root -eq $Result.Root } | Select-Object -First 1)
    $previousBytes = if ($previousSnapshot.Count -gt 0) { [long]$previousSnapshot[0].Bytes } else { [long]$Result.Bytes }
    $snapshot = [pscustomobject]@{ Time = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); Root = $Result.Root; Bytes = [long]$Result.Bytes; Delta = ([long]$Result.Bytes - $previousBytes); Files = [int]$Result.FileCount; Folders = @($Result.FolderSummary) }
    $script:SnapshotRows.Insert(0, $snapshot)
    while ($script:SnapshotRows.Count -gt 2000) { $script:SnapshotRows.RemoveAt($script:SnapshotRows.Count - 1) }
    Save-TrackingHistory
    $snapshotNote = if ($previousSnapshot.Count -gt 0) { 'Change since the previous scan of this folder' } else { 'First saved size snapshot for this folder' }
    Add-ActivityRow 'Scan snapshot' $Result.Root ([long]$snapshot.Delta) $snapshotNote
    Refresh-LargeFilesGrid
    $script:ScanSummary.Text = (Format-Bytes $Result.Bytes) + ' across ' + $Result.FileCount.ToString('N0') + ' files'
    $script:ScanPathLabel.Text = $Result.Root + ' · showing the 300 largest files'
    if ($Result.Errors -gt 0) { $script:ScanPathLabel.Text += ' · some protected folders were skipped' }
    $script:ReviewNote.Text = 'Review before removing anything. File size and age do not tell us whether it is important.'
    Build-FolderTree $Result.Root
    Update-Treemap $Result.Root
    Update-ReviewGrid
    Update-ScanComparisonChoices
    Start-FolderWatcher $Result.Root
}

function Start-Scan([string]$Folder) {
    if ($script:ScanAsync -and -not $script:ScanAsync.IsCompleted) { return }
    if (-not (Test-Path -LiteralPath $Folder -PathType Container)) { return }
    $script:LastScanFolder = $Folder
    Save-AppSettings
    $script:ScanPathLabel.Text = "Scanning $Folder ..."
    $script:ScanProgress.Visible = $true
    $script:ScanButton.Enabled = $false
    $script:CancelScanButton.Visible = $true
    $script:CancelScanButton.Enabled = $true
    $script:FileCountLabel.Text = 'Preparing scan…'
    $scanScript = {
        param([string]$base, $progressQueue, $cancelToken, $excludedSettings)
        $files = [System.Collections.Generic.List[object]]::new()
        $folderOrder = [System.Collections.Generic.List[string]]::new()
        $downloadRoot = (Join-Path $env:USERPROFILE 'Downloads').TrimEnd('\') + '\'
        $oldCutoff = (Get-Date).AddDays(-90)
        $fileIndex = @{}
        $folderSizes = @{}
        $typeStats = @{}
        $bytes = [long]0
        $fileCount = 0
        $errors = 0
        $folderCount = 0
        $queue = [System.Collections.Generic.Queue[string]]::new()
        $queue.Enqueue($base)
        while ($queue.Count -gt 0 -and -not $cancelToken.IsCancellationRequested) {
            $current = $queue.Dequeue()
            $excluded = $false
            foreach ($excludedPath in $excludedSettings.Paths) {
                $normalized = ([string]$excludedPath).TrimEnd('\')
                if ($current.Equals($normalized, [System.StringComparison]::OrdinalIgnoreCase) -or $current.StartsWith(($normalized + '\'), [System.StringComparison]::OrdinalIgnoreCase)) { $excluded = $true; break }
            }
            if ($excluded) { continue }
            $folderCount++
            $folderOrder.Add($current)
            if (($folderCount % 25) -eq 0) { $progressQueue.Enqueue([pscustomobject]@{ Source = 'ScanProgress'; Folders = $folderCount; Files = $fileCount }) }
            try {
                if (-not $folderSizes.ContainsKey($current)) { $folderSizes[$current] = [long]0 }
                foreach ($file in [System.IO.Directory]::EnumerateFiles($current)) {
                    if ($cancelToken.IsCancellationRequested) { break }
                    try {
                        $item = [System.IO.FileInfo]::new($file)
                        $bytes += $item.Length
                        $fileCount++
                        $fileIndex[$item.FullName] = [long]$item.Length
                        $extension = $item.Extension.ToLowerInvariant()
                        if (-not $extension) { $extension = '(no extension)' }
                        if (-not $typeStats.ContainsKey($extension)) { $typeStats[$extension] = [pscustomobject]@{ Extension = $extension; Count = [long]0; Bytes = [long]0 } }
                        $typeStats[$extension].Count++
                        $typeStats[$extension].Bytes += [long]$item.Length
                        $folderSizes[$current] = [long]$folderSizes[$current] + [long]$item.Length
                        if ($files.Count -ge 300 -and [long]$item.Length -le [long]$files[0].Size) { continue }
                        $hint = 'Review purpose before cleanup'
                        $extension = $item.Extension.ToLowerInvariant()
                        if ($item.FullName.StartsWith($downloadRoot, [System.StringComparison]::OrdinalIgnoreCase) -and $item.LastWriteTime -lt $oldCutoff) {
                            $hint = 'Older download · review if no longer needed'
                        } elseif ($extension -in @('.exe','.msi','.msix','.appx') -and $item.LastWriteTime -lt $oldCutoff) {
                            $hint = 'Older installer · review whether you still need the setup file'
                        } elseif ($extension -in @('.tmp','.temp','.bak')) {
                            $hint = 'Temporary or backup type · confirm it is safe to remove'
                        } elseif ($item.Length -ge 1GB) {
                            $hint = 'Large file · confirm you still need it'
                        }
                        $candidate = [pscustomobject]@{ Name = $item.Name; Size = [long]$item.Length; Modified = $item.LastWriteTime.ToString('yyyy-MM-dd'); Hint = $hint; Path = $item.FullName }
                        if ($files.Count -lt 300) {
                            $files.Add($candidate)
                            $position = $files.Count - 1
                            while ($position -gt 0) {
                                $parent = [int][math]::Floor(($position - 1) / 2)
                                if ([long]$files[$parent].Size -le [long]$files[$position].Size) { break }
                                $swap = $files[$parent]; $files[$parent] = $files[$position]; $files[$position] = $swap
                                $position = $parent
                            }
                        } else {
                            $files[0] = $candidate
                            $position = 0
                            while (($position * 2 + 1) -lt $files.Count) {
                                $child = $position * 2 + 1
                                if (($child + 1) -lt $files.Count -and [long]$files[$child + 1].Size -lt [long]$files[$child].Size) { $child++ }
                                if ([long]$files[$position].Size -le [long]$files[$child].Size) { break }
                                $swap = $files[$position]; $files[$position] = $files[$child]; $files[$child] = $swap
                                $position = $child
                            }
                        }
                    } catch { $errors++ }
                }
                foreach ($directory in [System.IO.Directory]::EnumerateDirectories($current)) {
                    try {
                        $attributes = [System.IO.File]::GetAttributes($directory)
                        $excludeChild = $false
                        foreach ($excludedPath in $excludedSettings.Paths) {
                            $normalized = ([string]$excludedPath).TrimEnd('\')
                            if ($directory.Equals($normalized, [System.StringComparison]::OrdinalIgnoreCase) -or $directory.StartsWith(($normalized + '\'), [System.StringComparison]::OrdinalIgnoreCase)) { $excludeChild = $true; break }
                        }
                        if (($attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0 -and -not $excludeChild) { $queue.Enqueue($directory) }
                    } catch { $errors++ }
                }
            } catch { $errors++ }
        }
        for ($i = $folderOrder.Count - 1; $i -gt 0; $i--) {
            $childPath = $folderOrder[$i]
            $parentPath = [System.IO.Path]::GetDirectoryName($childPath)
            if ($parentPath -and $folderSizes.ContainsKey($parentPath)) { $folderSizes[$parentPath] = [long]$folderSizes[$parentPath] + [long]$folderSizes[$childPath] }
        }
        $folderSummary = @($folderSizes.GetEnumerator() | Where-Object { $_.Key -ne $base } | Sort-Object Value -Descending | Select-Object -First 100 | ForEach-Object { [pscustomobject]@{ Path = [string]$_.Key; Bytes = [long]$_.Value } })
        [pscustomobject]@{ Files = @($files | Sort-Object Size -Descending | Select-Object -First 300); TypeStats = @($typeStats.Values | Sort-Object Bytes -Descending | Select-Object -First 50); FolderSummary = $folderSummary; Index = $fileIndex; FolderSizes = $folderSizes; Bytes = $bytes; FileCount = $fileCount; Errors = $errors; Root = $base; IsCancelled = $cancelToken.IsCancellationRequested }
    }
    try {
        $script:ScanRunspace = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
        $script:ScanRunspace.ApartmentState = [System.Threading.ApartmentState]::MTA
        $script:ScanRunspace.ThreadOptions = [System.Management.Automation.Runspaces.PSThreadOptions]::ReuseThread
        $script:ScanRunspace.Open()
        $script:ScanPowerShell = [powershell]::Create()
        $script:ScanPowerShell.Runspace = $script:ScanRunspace
        $script:ScanCancellation = [System.Threading.CancellationTokenSource]::new()
        $excludedSettings = [pscustomobject]@{ Paths = @($script:ExcludedFolders.ToArray()) }
        [void]$script:ScanPowerShell.AddScript($scanScript.ToString()).AddArgument($Folder).AddArgument($script:EventQueue).AddArgument($script:ScanCancellation.Token).AddArgument($excludedSettings)
        $script:ScanAsync = $script:ScanPowerShell.BeginInvoke()
    } catch {
        $script:ScanButton.Enabled = $true
        $script:ScanProgress.Visible = $false
        $script:CancelScanButton.Visible = $false
        $script:ScanPathLabel.Text = 'Scan could not start · ' + $_.Exception.Message
        if ($script:ScanPowerShell) { $script:ScanPowerShell.Dispose(); $script:ScanPowerShell = $null }
        if ($script:ScanRunspace) { $script:ScanRunspace.Dispose(); $script:ScanRunspace = $null }
        if ($script:ScanCancellation) { $script:ScanCancellation.Dispose(); $script:ScanCancellation = $null }
    }
}

function Get-InstalledApps {
    $paths = @(
        'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    $items = foreach ($path in $paths) {
        Get-ItemProperty -Path $path -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -and $_.EstimatedSize -gt 0 } | ForEach-Object {
            [pscustomobject]@{ Name = [string]$_.DisplayName; Publisher = [string]$_.Publisher; Bytes = ([long]$_.EstimatedSize * 1KB); Version = [string]$_.DisplayVersion; Location = [string]$_.InstallLocation }
        }
    }
    return @($items | Group-Object { $_.Name + '|' + $_.Publisher } | ForEach-Object { $_.Group | Sort-Object Bytes -Descending | Select-Object -First 1 } | Sort-Object Bytes -Descending)
}

# Main window
$form = [System.Windows.Forms.Form]::new()
$script:Form = $form
$form.Text = 'Storage Tracker'
$form.StartPosition = 'CenterScreen'
$form.Size = [System.Drawing.Size]::new(1120, 760)
$form.MinimumSize = [System.Drawing.Size]::new(900, 620)
$form.BackColor = $script:Theme.Background
$form.ForeColor = $script:Theme.Foreground
$form.Font = [System.Drawing.Font]::new('Segoe UI', 9)

$root = [System.Windows.Forms.TableLayoutPanel]::new()
$root.Dock = 'Fill'
$root.Padding = [System.Windows.Forms.Padding]::new(24, 18, 24, 18)
$root.ColumnCount = 1
$root.RowCount = 3
$root.RowStyles.Add([System.Windows.Forms.RowStyle]::new('AutoSize'))
$root.RowStyles.Add([System.Windows.Forms.RowStyle]::new('AutoSize'))
$root.RowStyles.Add([System.Windows.Forms.RowStyle]::new('Percent', 100))
$form.Controls.Add($root)

$header = [System.Windows.Forms.TableLayoutPanel]::new()
$header.Dock = 'Top'
$header.ColumnCount = 2
$header.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new('Percent', 100))
$header.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new('AutoSize'))
$titleBlock = [System.Windows.Forms.FlowLayoutPanel]::new()
$titleBlock.FlowDirection = 'TopDown'
$titleBlock.AutoSize = $true
$titleBlock.WrapContents = $false
$titleBlock.Controls.Add((New-Label 'Storage Tracker' 22 $true))
$titleBlock.Controls.Add((New-Label 'See what is using space. Keep the decision to clean up in your hands.' 10 $false $script:Theme.Muted))
$header.Controls.Add($titleBlock, 0, 0)
$header.Controls.Add((New-Label 'LOCAL ONLY' 9 $true $script:Theme.Green), 1, 0)
$root.Controls.Add($header, 0, 0)

$disclaimer = New-Label 'No automatic cleanup. A selected file can move to the Recycle Bin only after confirmation. History stays on this computer.' 9 $false $script:Theme.Muted
$disclaimer.Margin = [System.Windows.Forms.Padding]::new(0, 12, 0, 14)
$root.Controls.Add($disclaimer, 0, 1)

$tabs = [System.Windows.Forms.TabControl]::new()
$tabs.Dock = 'Fill'
$tabs.Font = [System.Drawing.Font]::new('Segoe UI Semibold', 9)
$tabs.Padding = [System.Drawing.Point]::new(14, 6)
$root.Controls.Add($tabs, 0, 2)

# Overview tab
$overview = [System.Windows.Forms.TabPage]::new('Overview')
$overview.BackColor = $script:Theme.Background
$overview.Padding = [System.Windows.Forms.Padding]::new(16)
$tabs.TabPages.Add($overview)
$overviewLayout = [System.Windows.Forms.TableLayoutPanel]::new()
$overviewLayout.Dock = 'Fill'
$overviewLayout.ColumnCount = 1
$overviewLayout.RowCount = 4
$overviewLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('AutoSize'))
$overviewLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('AutoSize'))
$overviewLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('AutoSize'))
$overviewLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('Percent', 100))
$overview.Controls.Add($overviewLayout)
$overviewLayout.Controls.Add((New-Label 'Your drives' 16 $true), 0, 0)
$drives = [System.Windows.Forms.FlowLayoutPanel]::new()
$drives.Dock = 'Top'
$drives.AutoSize = $true
$drives.WrapContents = $true
$drives.Margin = [System.Windows.Forms.Padding]::new(0, 12, 0, 20)
foreach ($drive in [System.IO.DriveInfo]::GetDrives() | Where-Object { $_.IsReady -and $_.DriveType -in @('Fixed','Removable') }) {
    $card = [System.Windows.Forms.Panel]::new()
    $card.Size = [System.Drawing.Size]::new(270, 112)
    $card.BackColor = $script:Theme.Panel
    $card.Margin = [System.Windows.Forms.Padding]::new(0, 0, 14, 12)
    $used = $drive.TotalSize - $drive.AvailableFreeSpace
    $pct = if ($drive.TotalSize -gt 0) { [math]::Min(100, [math]::Max(0, [math]::Round(100 * $used / $drive.TotalSize))) } else { 0 }
    $driveTitle = New-Label ($drive.Name + '  ·  ' + $drive.VolumeLabel) 10 $true
    $driveTitle.Location = [System.Drawing.Point]::new(14, 14)
    $card.Controls.Add($driveTitle)
    $usedLabel = New-Label ((Format-Bytes $used) + ' used of ' + (Format-Bytes $drive.TotalSize)) 9 $false $script:Theme.Muted
    $usedLabel.Location = [System.Drawing.Point]::new(14, 42)
    $card.Controls.Add($usedLabel)
    $bar = [System.Windows.Forms.ProgressBar]::new()
    $bar.Location = [System.Drawing.Point]::new(14, 70)
    $bar.Size = [System.Drawing.Size]::new(238, 12)
    $bar.Style = 'Continuous'
    $bar.Value = [int]$pct
    $card.Controls.Add($bar)
    $freeLabel = New-Label ($pct.ToString() + '% used  ·  ' + (Format-Bytes $drive.AvailableFreeSpace) + ' free') 8 $false $script:Theme.Muted
    $freeLabel.Location = [System.Drawing.Point]::new(14, 88)
    $card.Controls.Add($freeLabel)
    $drives.Controls.Add($card)
}
$overviewLayout.Controls.Add($drives, 0, 1)
$overviewLayout.Controls.Add((New-Label 'Start with a folder' 16 $true), 0, 2)
$startPanel = [System.Windows.Forms.FlowLayoutPanel]::new()
$startPanel.Dock = 'Top'
$startPanel.AutoSize = $true
$startPanel.Margin = [System.Windows.Forms.Padding]::new(0, 14, 0, 0)
$chooseFolder = New-Button 'Choose folder to scan' $true
$startPanel.Controls.Add($chooseFolder)
$script:SpaceWarningLabel = New-Label 'Drive space status will appear here.' 9 $false $script:Theme.Green
$startPanel.Controls.Add($script:SpaceWarningLabel)
$startPanel.Controls.Add((New-Label 'Large files are sorted by size. Protected folders may be skipped.' 9 $false $script:Theme.Muted))
$overviewLayout.Controls.Add($startPanel, 0, 3)

# Large files tab
$filesTab = [System.Windows.Forms.TabPage]::new('Large files')
$filesTab.BackColor = $script:Theme.Background
$filesTab.Padding = [System.Windows.Forms.Padding]::new(16)
$tabs.TabPages.Add($filesTab)
$filesLayout = [System.Windows.Forms.TableLayoutPanel]::new()
$filesLayout.Dock = 'Fill'
$filesLayout.ColumnCount = 1
$filesLayout.RowCount = 3
$filesLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('AutoSize'))
$filesLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('AutoSize'))
$filesLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('Percent', 100))
$filesTab.Controls.Add($filesLayout)
$filesHeader = [System.Windows.Forms.FlowLayoutPanel]::new()
$filesHeader.Dock = 'Top'
$filesHeader.AutoSize = $true
$script:ScanSummary = New-Label 'No scan yet' 14 $true
$script:ScanPathLabel = New-Label 'Choose a folder to see its largest files.' 9 $false $script:Theme.Muted
$filesHeader.Controls.Add($script:ScanSummary)
$filesHeader.Controls.Add($script:ScanPathLabel)
$filesLayout.Controls.Add($filesHeader, 0, 0)
$fileActions = [System.Windows.Forms.FlowLayoutPanel]::new()
$fileActions.Dock = 'Top'
$fileActions.AutoSize = $true
$script:ScanButton = New-Button 'Choose folder and scan' $true
$script:ScanProgress = [System.Windows.Forms.ProgressBar]::new()
$script:ScanProgress.Style = 'Marquee'
$script:ScanProgress.Size = [System.Drawing.Size]::new(120, 20)
$script:ScanProgress.Visible = $false
$script:CancelScanButton = New-Button 'Cancel scan'
$script:CancelScanButton.Visible = $false
$script:FileSearch = [System.Windows.Forms.TextBox]::new()
$script:FileSearch.Width = 170
$script:FileSearch.Height = 28
$script:FileSearch.BackColor = $script:Theme.Panel2
$script:FileSearch.ForeColor = $script:Theme.Foreground
$script:FileSearch.BorderStyle = 'FixedSingle'
$script:FileSearch.AccessibleName = 'Search files by name or path'
$script:FileTypeFilter = [System.Windows.Forms.ComboBox]::new()
$script:FileTypeFilter.DropDownStyle = 'DropDownList'
$script:FileTypeFilter.Width = 130
$script:FileTypeFilter.BackColor = $script:Theme.Panel2
$script:FileTypeFilter.ForeColor = $script:Theme.Foreground
[void]$script:FileTypeFilter.Items.AddRange([object[]]@('All types','Images','Videos','Audio','Documents','Archives','Installers','Code','Other'))
$script:FileTypeFilter.SelectedIndex = 0
$script:FileSort = [System.Windows.Forms.ComboBox]::new()
$script:FileSort.DropDownStyle = 'DropDownList'
$script:FileSort.Width = 130
$script:FileSort.BackColor = $script:Theme.Panel2
$script:FileSort.ForeColor = $script:Theme.Foreground
[void]$script:FileSort.Items.AddRange([object[]]@('Largest first','Name A-Z','Newest first','Oldest first'))
$script:FileSort.SelectedIndex = 0
$script:OpenFileButton = New-Button 'Open location'
$script:OpenFileButton.Enabled = $false
$script:ExportFilesButton = New-Button 'Export CSV'
$script:DuplicateButton = New-Button 'Find exact duplicates'
$script:CancelDuplicateButton = New-Button 'Cancel duplicate check'
$script:CancelDuplicateButton.Enabled = $false
$script:RecycleFileButton = New-Button 'Move selected to Recycle Bin'
$script:RecycleFileButton.Enabled = $false
$script:FileCountLabel = New-Label 'Scan a folder to view files' 9 $false $script:Theme.Muted
$fileActions.Controls.Add($script:ScanButton)
$fileActions.Controls.Add($script:CancelScanButton)
$fileActions.Controls.Add((New-Label 'Find' 9 $false $script:Theme.Muted))
$fileActions.Controls.Add($script:FileSearch)
$fileActions.Controls.Add($script:FileTypeFilter)
$fileActions.Controls.Add($script:FileSort)
$fileActions.Controls.Add($script:OpenFileButton)
$fileActions.Controls.Add($script:ExportFilesButton)
$fileActions.Controls.Add($script:DuplicateButton)
$fileActions.Controls.Add($script:CancelDuplicateButton)
$fileActions.Controls.Add($script:RecycleFileButton)
$fileActions.Controls.Add($script:ScanProgress)
$fileActions.Controls.Add($script:FileCountLabel)
$filesLayout.Controls.Add($fileActions, 0, 1)
$fileBottom = [System.Windows.Forms.Panel]::new()
$fileBottom.Dock = 'Fill'
$script:LargeFilesGrid = New-Grid @('File', 'Size', 'Modified', 'Review hint', 'Location')
$script:LargeFilesGrid.Columns[0].FillWeight = 28
$script:LargeFilesGrid.Columns[1].FillWeight = 10
$script:LargeFilesGrid.Columns[2].FillWeight = 14
$script:LargeFilesGrid.Columns[3].FillWeight = 28
$script:LargeFilesGrid.Columns[4].FillWeight = 40
$fileBottom.Controls.Add($script:LargeFilesGrid)
$script:ReviewNote = New-Label 'File age or size alone cannot tell us whether a file is important.' 9 $false $script:Theme.Amber
$script:ReviewNote.Dock = 'Bottom'
$script:ReviewNote.Padding = [System.Windows.Forms.Padding]::new(2, 8, 2, 8)
$fileBottom.Controls.Add($script:ReviewNote)
$filesLayout.Controls.Add($fileBottom, 0, 2)
$script:FileSearch.Add_TextChanged({ Refresh-LargeFilesGrid })
$script:FileTypeFilter.Add_SelectedIndexChanged({ Refresh-LargeFilesGrid })
$script:FileSort.Add_SelectedIndexChanged({ Refresh-LargeFilesGrid })
$script:LargeFilesGrid.add_SelectionChanged({
    $hasSelection = ($script:LargeFilesGrid.SelectedRows.Count -gt 0)
    $script:OpenFileButton.Enabled = $hasSelection
    $script:RecycleFileButton.Enabled = $hasSelection
    if ($hasSelection) {
        $row = $script:LargeFilesGrid.SelectedRows[0]
        $path = [string]$row.Cells[4].Value
        if ($script:KeepPaths.Contains($path)) {
            $script:RecycleFileButton.Enabled = $false
            $script:ReviewNote.Text = 'Marked to keep  ·  ' + $path
        } else { $script:ReviewNote.Text = [string]$row.Cells[0].Value + '  ·  ' + [string]$row.Cells[1].Value + '  ·  ' + $path }
    } else {
        $script:ReviewNote.Text = 'File age or size cannot tell us whether a file is important. Review before removing anything.'
    }
})
$script:OpenFileButton.Add_Click({
    if ($script:LargeFilesGrid.SelectedRows.Count -gt 0) {
        $selectedPath = [string]$script:LargeFilesGrid.SelectedRows[0].Cells[4].Value
        if (Test-Path -LiteralPath $selectedPath) { Start-Process explorer.exe -ArgumentList "/select,`"$selectedPath`"" }
    }
})
$script:RecycleFileButton.Add_Click({
    if ($script:LargeFilesGrid.SelectedRows.Count -eq 0) { return }
    $selected = $script:LargeFilesGrid.SelectedRows[0]
    $selectedPath = [string]$selected.Cells[4].Value
    if ($script:KeepPaths.Contains($selectedPath)) {
        [System.Windows.Forms.MessageBox]::Show('This file is marked to keep. Remove its keep mark in Review queue first.', 'Storage Tracker') | Out-Null
        return
    }
    $selectedSize = [string]$selected.Cells[1].Value
    $answer = [System.Windows.Forms.MessageBox]::Show("Move this selected file to the Recycle Bin?`n`n$selectedSize  $selectedPath`n`nYou can restore it from the Recycle Bin.", 'Confirm file cleanup', [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning)
    if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    try {
        Add-Type -AssemblyName Microsoft.VisualBasic
        [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($selectedPath, [Microsoft.VisualBasic.FileIO.UIOption]::OnlyErrorDialogs, [Microsoft.VisualBasic.FileIO.RecycleOption]::SendToRecycleBin)
        $script:TopScanFiles = @($script:TopScanFiles | Where-Object { $_.Path -ne $selectedPath })
        Refresh-LargeFilesGrid
        $script:ReviewNote.Text = 'Moved to the Recycle Bin. Rescan to refresh folder and drive totals.'
    } catch {
        [System.Windows.Forms.MessageBox]::Show('Could not move this file to the Recycle Bin: ' + $_.Exception.Message, 'Storage Tracker') | Out-Null
    }
})
$script:ExportFilesButton.Add_Click({ Export-GridCsv $script:LargeFilesGrid })
$script:DuplicateButton.Add_Click({ Start-DuplicateScan })
$script:CancelDuplicateButton.Add_Click({
    if ($script:DuplicateJob) {
        Stop-Job -Job $script:DuplicateJob -ErrorAction SilentlyContinue
        $script:DuplicateStatus.Text = 'Duplicate check cancelled.'
        $script:CancelDuplicateButton.Enabled = $false
    }
})
$script:CancelScanButton.Add_Click({
    if ($script:ScanCancellation) {
        $script:ScanCancellation.Cancel()
        $script:ScanPathLabel.Text = 'Stopping scan…'
        $script:CancelScanButton.Enabled = $false
    }
})

# Map and hierarchy tab
$mapTab = [System.Windows.Forms.TabPage]::new('Map & tree')
$mapTab.BackColor = $script:Theme.Background
$mapTab.Padding = [System.Windows.Forms.Padding]::new(16)
$tabs.TabPages.Add($mapTab)
$mapLayout = [System.Windows.Forms.TableLayoutPanel]::new()
$mapLayout.Dock = 'Fill'
$mapLayout.ColumnCount = 1
$mapLayout.RowCount = 3
$mapLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('AutoSize'))
$mapLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('AutoSize'))
$mapLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('Percent', 100))
$mapTab.Controls.Add($mapLayout)
$script:MapTitle = New-Label 'Scan a folder to build its storage map.' 13 $true
$mapLayout.Controls.Add($script:MapTitle, 0, 0)
$mapLayout.Controls.Add((New-Label 'Folder sizes are proportional. Select folders in the tree to inspect each level.' 9 $false $script:Theme.Muted), 0, 1)
$mapSplit = [System.Windows.Forms.SplitContainer]::new()
$mapSplit.Dock = 'Fill'
$mapSplit.Size = [System.Drawing.Size]::new(900, 500)
$mapSplit.SplitterDistance = 310
$mapSplit.BackColor = $script:Theme.Border
$mapLayout.Controls.Add($mapSplit, 0, 2)
$script:FolderTree = [System.Windows.Forms.TreeView]::new()
$script:FolderTree.Dock = 'Fill'
$script:FolderTree.BackColor = $script:Theme.Panel
$script:FolderTree.ForeColor = $script:Theme.Foreground
$script:FolderTree.BorderStyle = 'None'
$script:FolderTree.Font = [System.Drawing.Font]::new('Segoe UI', 9)
$treeMenu = [System.Windows.Forms.ContextMenuStrip]::new()
$excludeSelected = [System.Windows.Forms.ToolStripMenuItem]::new('Exclude this folder from future scans')
$clearExclusions = [System.Windows.Forms.ToolStripMenuItem]::new('Clear all scan exclusions')
$openTreeFolder = [System.Windows.Forms.ToolStripMenuItem]::new('Open folder in File Explorer')
[void]$treeMenu.Items.Add($excludeSelected)
[void]$treeMenu.Items.Add($clearExclusions)
[void]$treeMenu.Items.Add($openTreeFolder)
$script:FolderTree.ContextMenuStrip = $treeMenu
$script:FolderTree.add_NodeMouseClick({
    param($sender, $eventArgs)
    if ($eventArgs.Button -eq [System.Windows.Forms.MouseButtons]::Right) { $sender.SelectedNode = $eventArgs.Node }
})
$excludeSelected.add_Click({
    if ($script:FolderTree.SelectedNode -and $script:FolderTree.SelectedNode.Tag) {
        $path = [string]$script:FolderTree.SelectedNode.Tag
        if ($path.Equals($script:ScanRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
            [System.Windows.Forms.MessageBox]::Show('Choose a subfolder to exclude. The scan root cannot be excluded.', 'Storage Tracker') | Out-Null
            return
        }
        if (-not $script:ExcludedFolders.Contains($path)) { $script:ExcludedFolders.Add($path) }
        Save-AppSettings
        $script:WatchStatus.Text = 'Exclusion saved for future scans: ' + $path
    }
})
$clearExclusions.add_Click({
    $script:ExcludedFolders.Clear()
    Save-AppSettings
    $script:WatchStatus.Text = 'All scan exclusions cleared. Rescan to include those folders again.'
})
$openTreeFolder.add_Click({
    if ($script:FolderTree.SelectedNode -and (Test-Path -LiteralPath $script:FolderTree.SelectedNode.Tag)) { Start-Process explorer.exe -ArgumentList "`"$($script:FolderTree.SelectedNode.Tag)`"" }
})
$mapSplit.Panel1.Controls.Add($script:FolderTree)
$script:TreemapPanel = [System.Windows.Forms.Panel]::new()
$script:TreemapPanel.Dock = 'Fill'
$script:TreemapPanel.BackColor = $script:Theme.Panel
$mapSplit.Panel2.Controls.Add($script:TreemapPanel)
$script:MapTip = [System.Windows.Forms.ToolTip]::new()
$script:FolderTree.add_AfterSelect({ if ($_.Node.Tag) { Update-Treemap ([string]$_.Node.Tag) } })
$script:TreemapPanel.add_Paint({
    param($sender, $eventArgs)
    $eventArgs.Graphics.Clear($script:Theme.Panel)
    $script:TreemapRects = @()
    if ($script:TreemapItems.Count -gt 0) {
        Draw-TreemapBranch $eventArgs.Graphics $script:TreemapItems ([System.Drawing.RectangleF]::new(4, 4, ($sender.ClientSize.Width - 8), ($sender.ClientSize.Height - 8))) $true
    }
})
$script:TreemapPanel.add_MouseClick({
    param($sender, $eventArgs)
    foreach ($entry in $script:TreemapRects) {
        if ($entry.Bounds.Contains([float]$eventArgs.X, [float]$eventArgs.Y) -and $entry.Item.Kind -eq 'Folder') {
            foreach ($node in $script:FolderTree.SelectedNode.Nodes) {
                if ($node.Tag -eq $entry.Item.Path) { $script:FolderTree.SelectedNode = $node; break }
            }
            break
        } elseif ($entry.Bounds.Contains([float]$eventArgs.X, [float]$eventArgs.Y) -and $entry.Item.Kind -eq 'File') {
            if (Test-Path -LiteralPath $entry.Item.Path) { Start-Process explorer.exe -ArgumentList "/select,`"$($entry.Item.Path)`"" }
            break
        }
    }
})
$script:TreemapPanel.add_MouseMove({
    param($sender, $eventArgs)
    foreach ($entry in $script:TreemapRects) {
        if ($entry.Bounds.Contains([float]$eventArgs.X, [float]$eventArgs.Y)) {
            $script:MapTip.SetToolTip($sender, $entry.Item.Name + ' · ' + (Format-Bytes ([long]$entry.Item.Size)) + "`n" + $entry.Item.Path)
            return
        }
    }
    $script:MapTip.SetToolTip($sender, '')
})

# Activity history tab
$activityTab = [System.Windows.Forms.TabPage]::new('Activity')
$activityTab.BackColor = $script:Theme.Background
$activityTab.Padding = [System.Windows.Forms.Padding]::new(16)
$tabs.TabPages.Add($activityTab)
$activityLayout = [System.Windows.Forms.TableLayoutPanel]::new()
$activityLayout.Dock = 'Fill'
$activityLayout.ColumnCount = 1
$activityLayout.RowCount = 4
$activityLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('AutoSize'))
$activityLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('AutoSize'))
$activityLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('AutoSize'))
$activityLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('Percent', 100))
$activityTab.Controls.Add($activityLayout)
$activityLayout.Controls.Add((New-Label 'What changed, when, and where' 16 $true), 0, 0)
$script:WatchStatus = New-Label 'Scan a folder to start watching it.' 9 $false $script:Theme.Green
$watchControls = [System.Windows.Forms.FlowLayoutPanel]::new()
$watchControls.Dock = 'Top'
$watchControls.AutoSize = $true
$watchControls.Controls.Add($script:WatchStatus)
$script:PersistenceStatus = New-Label 'History saves in storage-tracker-data.' 9 $false $script:Theme.Muted
$watchControls.Controls.Add($script:PersistenceStatus)
$watchControls.Controls.Add((New-Label 'Scheduled rescans (while the app is open)' 9 $false $script:Theme.Muted))
$script:ScanSchedule = [System.Windows.Forms.ComboBox]::new()
$script:ScanSchedule.DropDownStyle = 'DropDownList'
$script:ScanSchedule.Width = 160
$script:ScanSchedule.BackColor = $script:Theme.Panel2
$script:ScanSchedule.ForeColor = $script:Theme.Foreground
$script:ScanSchedule.DisplayMember = 'Label'
$intervalOptions = @(
    [pscustomobject]@{ Label = 'Off'; Value = 0 },
    [pscustomobject]@{ Label = 'Every hour'; Value = 60 },
    [pscustomobject]@{ Label = 'Every 6 hours'; Value = 360 },
    [pscustomobject]@{ Label = 'Once a day'; Value = 1440 }
)
foreach ($option in $intervalOptions) { [void]$script:ScanSchedule.Items.Add($option) }
$script:ScanSchedule.SelectedIndex = 0
$script:ScanSchedule.Add_SelectedIndexChanged({ Update-ScanSchedule })
$watchControls.Controls.Add($script:ScanSchedule)
$script:AutoStartCheck = [System.Windows.Forms.CheckBox]::new()
$script:AutoStartCheck.Text = 'Open at Windows sign-in'
$script:AutoStartCheck.AutoSize = $true
$script:AutoStartCheck.ForeColor = $script:Theme.Foreground
$script:AutoStartCheck.BackColor = $script:Theme.Background
$script:AutoStartCheck.Add_CheckedChanged({
    if ($script:LoadingAutoStart) { return }
    try { Set-AutoStart $script:AutoStartCheck.Checked }
    catch {
        $script:LoadingAutoStart = $true
        $script:AutoStartCheck.Checked = -not $script:AutoStartCheck.Checked
        $script:LoadingAutoStart = $false
        [System.Windows.Forms.MessageBox]::Show('Could not update the sign-in shortcut: ' + $_.Exception.Message, 'Storage Tracker') | Out-Null
    }
})
$watchControls.Controls.Add($script:AutoStartCheck)
$activityLayout.Controls.Add($watchControls, 0, 1)
$activityFilters = [System.Windows.Forms.FlowLayoutPanel]::new()
$activityFilters.Dock = 'Top'
$activityFilters.AutoSize = $true
$activityFilters.Controls.Add((New-Label 'Search history' 9 $false $script:Theme.Muted))
$script:ActivitySearch = [System.Windows.Forms.TextBox]::new()
$script:ActivitySearch.Width = 220
$script:ActivitySearch.AccessibleName = 'Search activity paths and events'
$activityFilters.Controls.Add($script:ActivitySearch)
$script:ActivityPeriod = [System.Windows.Forms.ComboBox]::new()
$script:ActivityPeriod.DropDownStyle = 'DropDownList'
[void]$script:ActivityPeriod.Items.AddRange([object[]]@('All time','Today','Last 7 days','Last 30 days'))
$script:ActivityPeriod.SelectedIndex = 0
$activityFilters.Controls.Add($script:ActivityPeriod)
$script:ActivityCountLabel = New-Label '' 9 $false $script:Theme.Muted
$activityFilters.Controls.Add($script:ActivityCountLabel)
$activityLayout.Controls.Add($activityFilters, 0, 2)
$script:ActivityGrid = New-Grid @('Time', 'Event', 'Size change', 'Path', 'Details')
$script:ActivityGrid.Columns[0].FillWeight = 18
$script:ActivityGrid.Columns[1].FillWeight = 12
$script:ActivityGrid.Columns[2].FillWeight = 12
$script:ActivityGrid.Columns[3].FillWeight = 42
$script:ActivityGrid.Columns[4].FillWeight = 24
$activityLayout.Controls.Add($script:ActivityGrid, 0, 3)
$script:ActivitySearch.Add_TextChanged({ $script:ActivityFilterChanged = Get-Date })
$script:ActivityPeriod.Add_SelectedIndexChanged({ Update-ActivityGrid })

# Drive history tab
$driveHistoryTab = [System.Windows.Forms.TabPage]::new('Drive history')
$driveHistoryTab.BackColor = $script:Theme.Background
$driveHistoryTab.Padding = [System.Windows.Forms.Padding]::new(16)
$tabs.TabPages.Add($driveHistoryTab)
$driveHistoryLayout = [System.Windows.Forms.TableLayoutPanel]::new()
$driveHistoryLayout.Dock = 'Fill'
$driveHistoryLayout.ColumnCount = 1
$driveHistoryLayout.RowCount = 3
$driveHistoryLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('AutoSize'))
$driveHistoryLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('AutoSize'))
$driveHistoryLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('Percent', 100))
$driveHistoryTab.Controls.Add($driveHistoryLayout)
$driveHistoryLayout.Controls.Add((New-Label 'Drive space over time' 16 $true), 0, 0)
$driveControls = [System.Windows.Forms.FlowLayoutPanel]::new()
$driveControls.Dock = 'Top'
$driveControls.AutoSize = $true
$driveControls.Controls.Add((New-Label 'Drive' 9 $false $script:Theme.Muted))
$script:DriveChoice = [System.Windows.Forms.ComboBox]::new()
$script:DriveChoice.DropDownStyle = 'DropDownList'
$script:DriveChoice.Width = 180
$script:DriveChoice.BackColor = $script:Theme.Panel2
$script:DriveChoice.ForeColor = $script:Theme.Foreground
$driveControls.Controls.Add($script:DriveChoice)
$script:SampleNowButton = New-Button 'Record space now'
$driveControls.Controls.Add($script:SampleNowButton)
$driveControls.Controls.Add((New-Label 'Double-click a reading for possible files and app folders. Samples every minute while open.' 9 $false $script:Theme.Muted))
$driveHistoryLayout.Controls.Add($driveControls, 0, 1)
$driveSplit = [System.Windows.Forms.SplitContainer]::new()
$driveSplit.Dock = 'Fill'
$driveSplit.Orientation = 'Horizontal'
$driveSplit.Size = [System.Drawing.Size]::new(900, 500)
$driveSplit.SplitterDistance = 210
$script:DriveChart = [System.Windows.Forms.Panel]::new()
$script:DriveChart.Dock = 'Fill'
$script:DriveChart.BackColor = $script:Theme.Panel
$driveSplit.Panel1.Controls.Add($script:DriveChart)
$script:DriveHistoryGrid = New-Grid @('Time','Drive','Free space','Used space','Change in free space','Possible explanation')
$script:DriveHistoryGrid.Columns[0].FillWeight = 17
$script:DriveHistoryGrid.Columns[1].FillWeight = 12
$script:DriveHistoryGrid.Columns[2].FillWeight = 12
$script:DriveHistoryGrid.Columns[3].FillWeight = 12
$script:DriveHistoryGrid.Columns[4].FillWeight = 12
$script:DriveHistoryGrid.Columns[5].FillWeight = 35
$script:DriveHistoryGrid.add_CellDoubleClick({
    param($sender, $eventArgs)
    if ($eventArgs.RowIndex -ge 0) { Show-DriveChangeDetails $sender.Rows[$eventArgs.RowIndex].Tag }
})
$driveSplit.Panel2.Controls.Add($script:DriveHistoryGrid)
$driveHistoryLayout.Controls.Add($driveSplit, 0, 2)
$script:DriveChoice.Add_SelectedIndexChanged({ if ($script:DriveChart) { $script:DriveChart.Invalidate() } })
$script:SampleNowButton.Add_Click({ Sample-DriveSpace })
$script:DriveChart.add_Paint({
    param($sender, $eventArgs)
    $graphics = $eventArgs.Graphics
    $graphics.Clear($script:Theme.Panel)
    $selectedRoot = [string]$script:DriveChoice.SelectedItem
    if (-not $selectedRoot) {
        $graphics.DrawString('Waiting for a drive-space reading…', [System.Drawing.Font]::new('Segoe UI', 10), [System.Drawing.Brushes]::LightGray, 18, 18)
        return
    }
    $samples = @($script:DriveSamples | Where-Object { $_.Root -eq $selectedRoot } | Sort-Object { [datetime]$_.Time } | Select-Object -Last 60)
    if ($samples.Count -eq 0) { return }
    $left = 65.0; $top = 24.0; $right = [double]$sender.ClientSize.Width - 20; $bottom = [double]$sender.ClientSize.Height - 38
    if ($right -le $left -or $bottom -le $top) { return }
    $min = [double](($samples | Measure-Object -Property Free -Minimum).Minimum)
    $max = [double](($samples | Measure-Object -Property Free -Maximum).Maximum)
    if ($max -le $min) { $max = $min + 1 }
    $axisPen = [System.Drawing.Pen]::new($script:Theme.Border, 1)
    $linePen = [System.Drawing.Pen]::new($script:Theme.Accent, 3)
    $graphics.DrawLine($axisPen, [single]$left, [single]$top, [single]$left, [single]$bottom)
    $graphics.DrawLine($axisPen, [single]$left, [single]$bottom, [single]$right, [single]$bottom)
    $font = [System.Drawing.Font]::new('Segoe UI', 8)
    $brush = [System.Drawing.SolidBrush]::new($script:Theme.Muted)
    $graphics.DrawString((Format-Bytes ([long]$max)), $font, $brush, 4, [single]$top)
    $graphics.DrawString((Format-Bytes ([long]$min)), $font, $brush, 4, ([single]($bottom - 12)))
    $points = [System.Collections.Generic.List[System.Drawing.PointF]]::new()
    for ($i = 0; $i -lt $samples.Count; $i++) {
        $x = if ($samples.Count -eq 1) { ($left + $right) / 2 } else { $left + ($right - $left) * $i / ($samples.Count - 1) }
        $y = $bottom - ($bottom - $top) * (([double]$samples[$i].Free - $min) / ($max - $min))
        $points.Add([System.Drawing.PointF]::new([single]$x, [single]$y))
    }
    if ($points.Count -gt 1) { $graphics.DrawLines($linePen, $points.ToArray()) }
    foreach ($point in $points) { $graphics.FillEllipse([System.Drawing.Brushes]::LightSkyBlue, $point.X - 3, $point.Y - 3, 6, 6) }
    $graphics.DrawString(([datetime]$samples[0].Time).ToString('MMM d'), $font, $brush, [single]$left, [single]($bottom + 8))
    $graphics.DrawString(([datetime]$samples[-1].Time).ToString('MMM d'), $font, $brush, [single]($right - 48), [single]($bottom + 8))
    $axisPen.Dispose(); $linePen.Dispose(); $font.Dispose(); $brush.Dispose()
})

# Apps tab
$appsTab = [System.Windows.Forms.TabPage]::new('Apps')
$appsTab.BackColor = $script:Theme.Background
$appsTab.Padding = [System.Windows.Forms.Padding]::new(16)
$tabs.TabPages.Add($appsTab)
$appsLayout = [System.Windows.Forms.TableLayoutPanel]::new()
$appsLayout.Dock = 'Fill'
$appsLayout.ColumnCount = 1
$appsLayout.RowCount = 3
$appsLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('AutoSize'))
$appsLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('AutoSize'))
$appsLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('Percent', 100))
$appsTab.Controls.Add($appsLayout)
$appsLayout.Controls.Add((New-Label 'Installed apps by reported size' 16 $true), 0, 0)
$appsActions = [System.Windows.Forms.FlowLayoutPanel]::new()
$appsActions.Dock = 'Top'
$appsActions.AutoSize = $true
$appsActions.Controls.Add((New-Label 'Installer sizes are estimates. Scan AppData or ProgramData to inspect app-related folders.' 9 $false $script:Theme.Muted))
$script:RefreshApps = New-Button 'Refresh app list'
$appsActions.Controls.Add($script:RefreshApps)
$appsLayout.Controls.Add($appsActions, 0, 1)
$script:AppsGrid = New-Grid @('App', 'Reported size', 'Publisher', 'Version', 'Install location')
$script:AppsGrid.Columns[0].FillWeight = 42
$script:AppsGrid.Columns[1].FillWeight = 14
$script:AppsGrid.Columns[2].FillWeight = 18
$script:AppsGrid.Columns[3].FillWeight = 10
$script:AppsGrid.Columns[4].FillWeight = 26
$appsLayout.Controls.Add($script:AppsGrid, 0, 2)
$script:AppsGrid.add_CellDoubleClick({
    param($sender, $eventArgs)
    if ($eventArgs.RowIndex -ge 0) {
        $location = [string]$sender.Rows[$eventArgs.RowIndex].Cells[4].Value
        if ($location -and (Test-Path -LiteralPath $location)) { Start-Process explorer.exe -ArgumentList "`"$location`"" }
    }
})

# Downloads tab
$downloadsTab = [System.Windows.Forms.TabPage]::new('Downloads')
$downloadsTab.BackColor = $script:Theme.Background
$downloadsTab.Padding = [System.Windows.Forms.Padding]::new(16)
$tabs.TabPages.Add($downloadsTab)
$downloadsLayout = [System.Windows.Forms.TableLayoutPanel]::new()
$downloadsLayout.Dock = 'Fill'
$downloadsLayout.ColumnCount = 1
$downloadsLayout.RowCount = 3
$downloadsLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('AutoSize'))
$downloadsLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('AutoSize'))
$downloadsLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('Percent', 100))
$downloadsTab.Controls.Add($downloadsLayout)
$downloadsLayout.Controls.Add((New-Label 'Downloads tracked by this app' 16 $true), 0, 0)
$downloadTop = [System.Windows.Forms.FlowLayoutPanel]::new()
$downloadTop.Dock = 'Top'
$downloadTop.AutoSize = $true
$script:DownloadStatus = New-Label 'Starting download watch…' 9 $false $script:Theme.Green
$downloadTop.Controls.Add($script:DownloadStatus)
$downloadTop.Controls.Add((New-Label ' · History is local to this Windows account.' 9 $false $script:Theme.Muted))
$script:DownloadSearch = [System.Windows.Forms.TextBox]::new()
$script:DownloadSearch.Width = 150
$script:DownloadSearch.BackColor = $script:Theme.Panel2
$script:DownloadSearch.ForeColor = $script:Theme.Foreground
$script:DownloadSearch.AccessibleName = 'Search downloads'
$downloadTop.Controls.Add($script:DownloadSearch)
$script:DownloadCategoryFilter = [System.Windows.Forms.ComboBox]::new()
$script:DownloadCategoryFilter.DropDownStyle = 'DropDownList'
$script:DownloadCategoryFilter.Width = 120
$script:DownloadCategoryFilter.BackColor = $script:Theme.Panel2
$script:DownloadCategoryFilter.ForeColor = $script:Theme.Foreground
[void]$script:DownloadCategoryFilter.Items.AddRange([object[]]@('All types','Images','Videos','Audio','Documents','Archives','Installers','Other'))
$script:DownloadCategoryFilter.SelectedIndex = 0
$downloadTop.Controls.Add($script:DownloadCategoryFilter)
$script:DownloadDateFilter = [System.Windows.Forms.ComboBox]::new()
$script:DownloadDateFilter.DropDownStyle = 'DropDownList'
$script:DownloadDateFilter.Width = 130
$script:DownloadDateFilter.BackColor = $script:Theme.Panel2
$script:DownloadDateFilter.ForeColor = $script:Theme.Foreground
[void]$script:DownloadDateFilter.Items.AddRange([object[]]@('Any time','Today','Last 7 days','Older than 7 days'))
$script:DownloadDateFilter.SelectedIndex = 0
$downloadTop.Controls.Add($script:DownloadDateFilter)
$downloadsLayout.Controls.Add($downloadTop, 0, 1)
$script:DownloadGrid = New-Grid @('File', 'Size', 'Type', 'First seen', 'Location')
$script:DownloadGrid.Columns[0].FillWeight = 28
$script:DownloadGrid.Columns[1].FillWeight = 12
$script:DownloadGrid.Columns[2].FillWeight = 12
$script:DownloadGrid.Columns[3].FillWeight = 18
$script:DownloadGrid.Columns[4].FillWeight = 42
$downloadsLayout.Controls.Add($script:DownloadGrid, 0, 2)
$script:DownloadSearch.Add_TextChanged({ Update-DownloadGrid })
$script:DownloadCategoryFilter.Add_SelectedIndexChanged({ Update-DownloadGrid })
$script:DownloadDateFilter.Add_SelectedIndexChanged({ Update-DownloadGrid })

# Folder picking and app refresh actions
$chooseFolder.Add_Click({
    $dialog = [System.Windows.Forms.FolderBrowserDialog]::new()
    $dialog.Description = 'Choose a folder to scan for its largest files'
    $dialog.ShowNewFolderButton = $false
    if ($dialog.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) {
        $tabs.SelectedTab = $filesTab
        Start-Scan $dialog.SelectedPath
    }
})
$script:ScanButton.Add_Click({
    $dialog = [System.Windows.Forms.FolderBrowserDialog]::new()
    $dialog.Description = 'Choose a folder to scan for its largest files'
    $dialog.ShowNewFolderButton = $false
    if ($dialog.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) { Start-Scan $dialog.SelectedPath }
})
$script:RefreshApps.Add_Click({
    $script:AppsGrid.Rows.Clear()
    foreach ($app in Get-InstalledApps) {
        [void]$script:AppsGrid.Rows.Add($app.Name, (Format-Bytes $app.Bytes), $app.Publisher, $app.Version, $app.Location)
    }
})
$script:DownloadGrid.add_CellDoubleClick({
    param($sender, $eventArgs)
    if ($eventArgs.RowIndex -ge 0) {
        $path = [string]$sender.Rows[$eventArgs.RowIndex].Cells[4].Value
        if (Test-Path -LiteralPath $path) { Start-Process explorer.exe -ArgumentList "/select,`"$path`"" }
    }
})
$script:LargeFilesGrid.add_CellDoubleClick({
    param($sender, $eventArgs)
    if ($eventArgs.RowIndex -ge 0) {
        $path = [string]$sender.Rows[$eventArgs.RowIndex].Cells[4].Value
        if (Test-Path -LiteralPath $path) { Start-Process explorer.exe -ArgumentList "/select,`"$path`"" }
    }
})

# Review queue tab
$reviewTab = [System.Windows.Forms.TabPage]::new('Review queue')
$reviewTab.BackColor = $script:Theme.Background
$reviewTab.Padding = [System.Windows.Forms.Padding]::new(16)
$tabs.TabPages.Add($reviewTab)
$reviewLayout = [System.Windows.Forms.TableLayoutPanel]::new()
$reviewLayout.Dock = 'Fill'; $reviewLayout.ColumnCount = 1; $reviewLayout.RowCount = 3
$reviewLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('AutoSize'))
$reviewLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('AutoSize'))
$reviewLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('Percent', 100))
$reviewTab.Controls.Add($reviewLayout)
$reviewLayout.Controls.Add((New-Label 'Review files and remember what to keep' 16 $true), 0, 0)
$reviewControls = [System.Windows.Forms.FlowLayoutPanel]::new()
$reviewControls.Dock = 'Top'; $reviewControls.AutoSize = $true
$script:ReviewMode = [System.Windows.Forms.ComboBox]::new()
$script:ReviewMode.DropDownStyle = 'DropDownList'; $script:ReviewMode.Width = 130
[void]$script:ReviewMode.Items.AddRange([object[]]@('Suggestions','All scanned','Kept paths'))
$script:ReviewMode.SelectedIndex = 0
$reviewControls.Controls.Add($script:ReviewMode)
$reviewControls.Controls.Add((New-Label 'Older than' 9 $false $script:Theme.Muted))
$script:ReviewAge = [System.Windows.Forms.ComboBox]::new()
$script:ReviewAge.DropDownStyle = 'DropDownList'; $script:ReviewAge.Width = 95
[void]$script:ReviewAge.Items.AddRange([object[]]@(30,90,180,365))
$script:ReviewAge.SelectedItem = 90
$reviewControls.Controls.Add($script:ReviewAge)
$reviewControls.Controls.Add((New-Label 'days' 9 $false $script:Theme.Muted))
$keepButton = New-Button 'Mark to keep'
$unkeepButton = New-Button 'Remove keep mark'
$reviewOpen = New-Button 'Open location'
$archiveButton = New-Button 'Copy to archive folder'
$reviewControls.Controls.Add($keepButton); $reviewControls.Controls.Add($unkeepButton); $reviewControls.Controls.Add($reviewOpen); $reviewControls.Controls.Add($archiveButton)
$reviewControls.Controls.Add((New-Label 'Suggestions cover the largest 300 files from the last scan.' 9 $false $script:Theme.Muted))
$reviewLayout.Controls.Add($reviewControls, 0, 1)
$script:ReviewGrid = New-Grid @('File','Size','Modified','Reason to review','Location')
$reviewLayout.Controls.Add($script:ReviewGrid, 0, 2)
$script:ReviewMode.Add_SelectedIndexChanged({ Update-ReviewGrid })
$script:ReviewAge.Add_SelectedIndexChanged({
    if ($script:ReviewAge.SelectedItem) { $script:ReviewDays = [int]$script:ReviewAge.SelectedItem }
    if ($script:PreferencesLoaded) { Save-AppSettings; Update-ReviewGrid }
})
$keepButton.Add_Click({
    if ($script:ReviewGrid.SelectedRows.Count -eq 0) { return }
    $path = [string]$script:ReviewGrid.SelectedRows[0].Cells[4].Value
    if ($path) { [void]$script:KeepPaths.Add($path); Save-AppSettings; Update-ReviewGrid }
})
$unkeepButton.Add_Click({
    if ($script:ReviewGrid.SelectedRows.Count -eq 0) { return }
    $path = [string]$script:ReviewGrid.SelectedRows[0].Cells[4].Value
    if ($path -and $script:KeepPaths.Remove($path)) { Save-AppSettings; Update-ReviewGrid }
})
$reviewOpen.Add_Click({
    if ($script:ReviewGrid.SelectedRows.Count -eq 0) { return }
    $path = [string]$script:ReviewGrid.SelectedRows[0].Cells[4].Value
    if (Test-Path -LiteralPath $path -PathType Leaf) { Start-Process explorer.exe -ArgumentList "/select,`"$path`"" }
})
$archiveButton.Add_Click({
    if ($script:ReviewGrid.SelectedRows.Count -eq 0) { return }
    $source = [string]$script:ReviewGrid.SelectedRows[0].Cells[4].Value
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { return }
    $dialog = [System.Windows.Forms.FolderBrowserDialog]::new()
    $dialog.Description = 'Choose a folder for a copy of the selected file'
    try {
        if ($dialog.ShowDialog($form) -ne [System.Windows.Forms.DialogResult]::OK) { return }
        $destination = Join-Path $dialog.SelectedPath ([System.IO.Path]::GetFileName($source))
        if (Test-Path -LiteralPath $destination) {
            [System.Windows.Forms.MessageBox]::Show('A file with that name already exists in the destination. Choose another folder.', 'Storage Tracker') | Out-Null
            return
        }
        $answer = [System.Windows.Forms.MessageBox]::Show("Copy this file to the archive folder? The original stays in place.`n`n$destination", 'Copy to archive', [System.Windows.Forms.MessageBoxButtons]::YesNo)
        if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }
        Add-Type -AssemblyName Microsoft.VisualBasic
        [Microsoft.VisualBasic.FileIO.FileSystem]::CopyFile($source, $destination, [Microsoft.VisualBasic.FileIO.UIOption]::AllDialogs, [Microsoft.VisualBasic.FileIO.UICancelOption]::ThrowException)
        [System.Windows.Forms.MessageBox]::Show('Copy completed. The original file remains in place.', 'Storage Tracker') | Out-Null
    } catch {
        [System.Windows.Forms.MessageBox]::Show('Copy did not complete: ' + $_.Exception.Message, 'Storage Tracker') | Out-Null
    } finally { $dialog.Dispose() }
})

# Compare saved scans tab
$compareTab = [System.Windows.Forms.TabPage]::new('Compare scans')
$compareTab.BackColor = $script:Theme.Background
$compareTab.Padding = [System.Windows.Forms.Padding]::new(16)
$tabs.TabPages.Add($compareTab)
$compareLayout = [System.Windows.Forms.TableLayoutPanel]::new()
$compareLayout.Dock = 'Fill'; $compareLayout.ColumnCount = 1; $compareLayout.RowCount = 4
for ($i = 0; $i -lt 3; $i++) { $compareLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('AutoSize')) }
$compareLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('Percent', 100))
$compareTab.Controls.Add($compareLayout)
$compareLayout.Controls.Add((New-Label 'Compare saved folder scans' 16 $true), 0, 0)
$compareControls = [System.Windows.Forms.FlowLayoutPanel]::new()
$compareControls.Dock = 'Top'; $compareControls.AutoSize = $true
$script:CompareRoot = [System.Windows.Forms.ComboBox]::new()
$script:CompareRoot.DropDownStyle = 'DropDownList'; $script:CompareRoot.Width = 240
$script:CompareEarlier = [System.Windows.Forms.ComboBox]::new()
$script:CompareEarlier.DropDownStyle = 'DropDownList'; $script:CompareEarlier.Width = 210; $script:CompareEarlier.DisplayMember = 'Label'
$script:CompareLater = [System.Windows.Forms.ComboBox]::new()
$script:CompareLater.DropDownStyle = 'DropDownList'; $script:CompareLater.Width = 210; $script:CompareLater.DisplayMember = 'Label'
$compareControls.Controls.Add((New-Label 'Folder' 9 $false $script:Theme.Muted)); $compareControls.Controls.Add($script:CompareRoot)
$compareControls.Controls.Add((New-Label 'Earlier' 9 $false $script:Theme.Muted)); $compareControls.Controls.Add($script:CompareEarlier)
$compareControls.Controls.Add((New-Label 'Later' 9 $false $script:Theme.Muted)); $compareControls.Controls.Add($script:CompareLater)
$compareButton = New-Button 'Compare' $true
$compareControls.Controls.Add($compareButton)
$compareLayout.Controls.Add($compareControls, 0, 1)
$script:CompareStatus = New-Label 'Save two scans of the same folder to compare them.' 9 $false $script:Theme.Muted
$compareLayout.Controls.Add($script:CompareStatus, 0, 2)
$script:CompareGrid = New-Grid @('Folder','Earlier size','Later size','Change')
$compareLayout.Controls.Add($script:CompareGrid, 0, 3)
$script:CompareRoot.Add_SelectedIndexChanged({ Update-ComparisonDates })
$compareButton.Add_Click({ Show-ScanComparison })

# File type summary tab
$typesTab = [System.Windows.Forms.TabPage]::new('File types')
$typesTab.BackColor = $script:Theme.Background
$typesTab.Padding = [System.Windows.Forms.Padding]::new(16)
$tabs.TabPages.Add($typesTab)
$typesLayout = [System.Windows.Forms.TableLayoutPanel]::new()
$typesLayout.Dock = 'Fill'
$typesLayout.ColumnCount = 1
$typesLayout.RowCount = 3
$typesLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('AutoSize'))
$typesLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('AutoSize'))
$typesLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('Percent', 100))
$typesTab.Controls.Add($typesLayout)
$typesLayout.Controls.Add((New-Label 'File types by total space' 16 $true), 0, 0)
$typesLayout.Controls.Add((New-Label 'Double-click an extension to search the largest-file list for it.' 9 $false $script:Theme.Muted), 0, 1)
$script:FileTypeGrid = New-Grid @('Extension','File count','Total size')
$script:FileTypeGrid.Columns[0].FillWeight = 25
$script:FileTypeGrid.Columns[1].FillWeight = 25
$script:FileTypeGrid.Columns[2].FillWeight = 50
$typesLayout.Controls.Add($script:FileTypeGrid, 0, 2)
$script:FileTypeGrid.add_CellDoubleClick({
    param($sender, $eventArgs)
    if ($eventArgs.RowIndex -ge 0) {
        $extension = [string]$sender.Rows[$eventArgs.RowIndex].Cells[0].Value
        if ($extension -ne '(no extension)') { $script:FileSearch.Text = $extension }
        $tabs.SelectedTab = $filesTab
    }
})

# Exact duplicate results tab
$duplicatesTab = [System.Windows.Forms.TabPage]::new('Duplicates')
$duplicatesTab.BackColor = $script:Theme.Background
$duplicatesTab.Padding = [System.Windows.Forms.Padding]::new(16)
$tabs.TabPages.Add($duplicatesTab)
$duplicatesLayout = [System.Windows.Forms.TableLayoutPanel]::new()
$duplicatesLayout.Dock = 'Fill'
$duplicatesLayout.ColumnCount = 1
$duplicatesLayout.RowCount = 2
$duplicatesLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('AutoSize'))
$duplicatesLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new('Percent', 100))
$duplicatesTab.Controls.Add($duplicatesLayout)
$script:DuplicateStatus = New-Label 'Run a scan, then check the 300 largest files for exact duplicates.' 9 $false $script:Theme.Muted
$duplicatesLayout.Controls.Add($script:DuplicateStatus, 0, 0)
$script:DuplicateGrid = New-Grid @('SHA-256','Size','File','Location')
$script:DuplicateGrid.Columns[0].FillWeight = 25
$script:DuplicateGrid.Columns[1].FillWeight = 12
$script:DuplicateGrid.Columns[2].FillWeight = 23
$script:DuplicateGrid.Columns[3].FillWeight = 40
$duplicatesLayout.Controls.Add($script:DuplicateGrid, 0, 1)
$script:DuplicateGrid.add_CellDoubleClick({
    param($sender, $eventArgs)
    if ($eventArgs.RowIndex -ge 0) {
        $path = [string]$sender.Rows[$eventArgs.RowIndex].Cells[3].Value
        if (Test-Path -LiteralPath $path) { Start-Process explorer.exe -ArgumentList "/select,`"$path`"" }
    }
})

$script:EventTimer = [System.Windows.Forms.Timer]::new()
$script:EventTimer.Interval = 250
$script:EventTimer.add_Tick({
    if ($script:ActivityFilterChanged -and ((Get-Date) - $script:ActivityFilterChanged).TotalMilliseconds -ge 400) {
        $script:ActivityFilterChanged = $null
        Update-ActivityGrid
    }
    $queued = $null
    $processed = 0
    while ($processed -lt 200 -and $script:EventQueue.TryDequeue([ref]$queued)) {
        if ($queued.Source -eq 'Folder') { Add-ActivityRecord $queued.Path $queued.Kind $queued.OldPath }
        elseif ($queued.Source -eq 'Download') { Add-DownloadRecord $queued.Path }
        elseif ($queued.Source -eq 'ScanProgress') { $script:FileCountLabel.Text = "Scanning $($queued.Files) files in $($queued.Folders) folders…" }
        $queued = $null
        $processed++
    }
    if ($script:ScanAsync -and $script:ScanAsync.IsCompleted) {
        try {
            $scanOutput = @($script:ScanPowerShell.EndInvoke($script:ScanAsync))
            if ($script:ScanPowerShell.Streams.Error.Count -gt 0) { throw $script:ScanPowerShell.Streams.Error[0].ToString() }
            if ($scanOutput.Count -eq 0) { throw 'The scan finished without returning a result.' }
            if ($scanOutput[0].IsCancelled) {
                $script:ScanButton.Enabled = $true
                $script:CancelScanButton.Visible = $false
                $script:ScanProgress.Visible = $false
                $script:ScanPathLabel.Text = 'Scan cancelled. Start another scan when you are ready.'
                $script:FileCountLabel.Text = 'Partial results were not saved.'
            } else { Complete-Scan $scanOutput[0] }
        } catch {
            $script:ScanButton.Enabled = $true
            $script:ScanProgress.Visible = $false
            $script:ScanPathLabel.Text = 'Scan stopped · ' + $_.Exception.Message
        } finally {
            if ($script:ScanPowerShell) { $script:ScanPowerShell.Dispose(); $script:ScanPowerShell = $null }
            if ($script:ScanRunspace) { $script:ScanRunspace.Dispose(); $script:ScanRunspace = $null }
            if ($script:ScanCancellation) { $script:ScanCancellation.Dispose(); $script:ScanCancellation = $null }
            $script:ScanAsync = $null
        }
    }
    if ($script:DuplicateJob -and $script:DuplicateJob.State -notin @('Running','NotStarted')) {
        try {
            $hashedFiles = @(Receive-Job -Job $script:DuplicateJob -ErrorAction SilentlyContinue)
            $duplicateGroups = @($hashedFiles | Group-Object Hash | Where-Object { $_.Count -gt 1 })
            $script:DuplicateGrid.Rows.Clear()
            foreach ($group in $duplicateGroups) {
                foreach ($file in $group.Group) { [void]$script:DuplicateGrid.Rows.Add($group.Name, (Format-Bytes ([long]$file.Size)), $file.Name, $file.Path) }
            }
            if ($script:DuplicateJob.State -eq 'Stopped') { $script:DuplicateStatus.Text = 'Duplicate check cancelled.' }
            elseif ($duplicateGroups.Count -gt 0) { $script:DuplicateStatus.Text = "Found $($duplicateGroups.Count) exact duplicate group(s) among the largest scanned files." }
            else { $script:DuplicateStatus.Text = 'No exact duplicates found among the 300 largest scanned files.' }
        } catch {
            $script:DuplicateStatus.Text = 'Duplicate check failed · ' + $_.Exception.Message
        } finally {
            Remove-Job -Job $script:DuplicateJob -Force -ErrorAction SilentlyContinue
            $script:DuplicateJob = $null
            $script:CancelDuplicateButton.Enabled = $false
            $script:DuplicateButton.Enabled = ($script:TopScanFiles.Count -gt 1)
        }
    }
    if ($script:ActivityDirty -and ((Get-Date) - $script:LastActivityFlush).TotalSeconds -ge 5) {
        Save-TrackingHistory
        if ($script:ActivityGrid -and -not $script:ActivityGrid.IsDisposed) { Update-ActivityGrid }
        $script:ActivityDirty = $false
        $script:LastActivityFlush = Get-Date
    }
})

Import-LegacyAppData
Get-DownloadHistory
Update-DownloadGrid
$form.Add_Shown({
    Load-TrackingHistory
    if ($script:PersistenceMessages.Count -gt 0) {
        $script:PersistenceStatus.ForeColor = $script:Theme.Amber
        $script:PersistenceStatus.Text = ($script:PersistenceMessages -join ' ')
    }
    $savedInterval = Load-AppSettings
    $script:LoadingAutoStart = $true
    $script:AutoStartCheck.Checked = (Test-Path -LiteralPath (Get-StartupShortcutPath))
    $script:LoadingAutoStart = $false
    foreach ($option in $script:ScanSchedule.Items) { if ([int]$option.Value -eq $savedInterval) { $script:ScanSchedule.SelectedItem = $option; break } }
    $script:ReviewAge.SelectedItem = $script:ReviewDays
    $script:PreferencesLoaded = $true
    Update-ScanSchedule
    Update-ActivityGrid
    Update-ReviewGrid
    Update-ScanComparisonChoices
    Update-DriveHistoryGrid
    foreach ($drive in [System.IO.DriveInfo]::GetDrives() | Where-Object { $_.IsReady -and $_.DriveType -ne [System.IO.DriveType]::CDRom }) {
        if (-not $script:DriveChoice.Items.Contains($drive.RootDirectory.FullName)) { [void]$script:DriveChoice.Items.Add($drive.RootDirectory.FullName) }
    }
    if ($script:DriveChoice.Items.Count -gt 0 -and $script:DriveChoice.SelectedIndex -lt 0) { $script:DriveChoice.SelectedIndex = 0 }
    Sample-DriveSpace
    $script:DriveTimer = [System.Windows.Forms.Timer]::new()
    $script:DriveTimer.Interval = 60000
    $script:DriveTimer.add_Tick({ Sample-DriveSpace })
    $script:DriveTimer.Start()
    Start-CommonFolderWatchers
    Start-DownloadWatcher
    if ($script:LastScanFolder -and (Test-Path -LiteralPath $script:LastScanFolder -PathType Container)) { Start-FolderWatcher $script:LastScanFolder }
    $script:EventTimer.Start()
    if ($savedInterval -gt 0 -and $script:LastScanFolder -and (Test-Path -LiteralPath $script:LastScanFolder -PathType Container)) { Start-Scan $script:LastScanFolder }
})
$form.Add_FormClosed({
    try {
        if ($script:EventTimer) { $script:EventTimer.Stop(); $script:EventTimer.Dispose() }
        Stop-CommonFolderWatchers
        if ($script:ScanCancellation) { $script:ScanCancellation.Cancel() }
        if ($script:DuplicateJob) { Stop-Job -Job $script:DuplicateJob -ErrorAction SilentlyContinue; Remove-Job -Job $script:DuplicateJob -Force -ErrorAction SilentlyContinue }
        if ($script:DriveTimer) { $script:DriveTimer.Stop(); $script:DriveTimer.Dispose() }
        if ($script:ScanTimer) { $script:ScanTimer.Stop(); $script:ScanTimer.Dispose() }
        if ($script:ScanPowerShell -and $script:ScanAsync -and -not $script:ScanAsync.IsCompleted) { $script:ScanPowerShell.Stop() }
        if ($script:ScanPowerShell) { $script:ScanPowerShell.Dispose() }
        if ($script:ScanRunspace) { $script:ScanRunspace.Dispose() }
        if ($script:Watcher) { $script:Watcher.EnableRaisingEvents = $false; $script:Watcher.Dispose() }
        if ($script:ChangeWatcher) { $script:ChangeWatcher.EnableRaisingEvents = $false; $script:ChangeWatcher.Dispose() }
        $queued = $null
        while ($script:EventQueue.TryDequeue([ref]$queued)) {
            if ($queued.Source -eq 'Folder') { Add-ActivityRecord $queued.Path $queued.Kind $queued.OldPath }
            elseif ($queued.Source -eq 'Download') { Add-DownloadRecord $queued.Path }
            $queued = $null
        }
        Save-DownloadHistory
        Save-TrackingHistory
        Save-FolderHistory
        Save-DriveHistory
        Save-AppSettings
        Unregister-Event -SourceIdentifier 'StorageTracker.DownloadCreated' -ErrorAction SilentlyContinue
        Unregister-Event -SourceIdentifier 'StorageTracker.DownloadRenamed' -ErrorAction SilentlyContinue
        Unregister-Event -SourceIdentifier 'StorageTracker.WatchedCreated' -ErrorAction SilentlyContinue
        Unregister-Event -SourceIdentifier 'StorageTracker.WatchedChanged' -ErrorAction SilentlyContinue
        Unregister-Event -SourceIdentifier 'StorageTracker.WatchedDeleted' -ErrorAction SilentlyContinue
        Unregister-Event -SourceIdentifier 'StorageTracker.WatchedRenamed' -ErrorAction SilentlyContinue
    } catch { }
})

[void]$form.ShowDialog()

