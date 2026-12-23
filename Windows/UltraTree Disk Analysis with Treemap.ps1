#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Scans all local drives with UltraTree and publishes a disk-usage report and a treemap
    to two NinjaOne WYSIWYG custom fields.

.DESCRIPTION
    Runs a single UltraTree (Get-FolderSizes) scan across all drives, then writes:
      - treesize    : UltraTree's own HTML report (ConvertTo-NinjaOneHtml).
      - diskTreemap : A SpaceSniffer-style squarified treemap of one drive ($MapDrive), built
                      from the same scan results, plus top-folder, file-type and largest-file tables.

    UltraTree counts space actually allocated on disk, so online-only OneDrive/SharePoint files
    and the unallocated parts of sparse files are not counted in either field.

    The UltraTree module is installed from the PowerShell Gallery (AllUsers scope) at the pinned
    version if it is not already present. A local copy of the treemap page is saved to
    %TEMP%\DiskReport\DiskMap_<drive>.html (C:\Windows\Temp when run as SYSTEM).

    If the treemap HTML exceeds ~150,000 chars, the minimum tile area is doubled and the map is
    re-rendered until it fits (or the area cap is reached).

.PARAMETER UltraTreeVersion
    Pinned UltraTree module version. Change deliberately after testing a new release.

.PARAMETER FindDuplicates
    Have UltraTree detect duplicate files and report wasted space.

.PARAMETER Top
    Items returned per drive. Higher = more detailed treemap; the treesize report still shows
    its own top 40.

.PARAMETER MapDrive
    Drive to draw in the treemap. Overridden by the 'Map Drive' script variable when set.

.PARAMETER MapDepth
    Maximum folder nesting levels drawn in the treemap.

.PARAMETER MapHeight
    Treemap height in pixels.

.PARAMETER MapWidthPx
    Nominal treemap width in pixels used for layout math (rendered width is 100%).

.PARAMETER MapTopFiles
    Number of rows in the "Largest files" table.

.NOTES
    Run as SYSTEM.

    NinjaOne Script Variables:
    - Map Drive (String, optional): Drive letter to map, e.g. 'D:'. Default: $env:SystemDrive.

    NinjaOne Custom Fields (Device, WYSIWYG):
    - treesize    : UltraTree report.
    - diskTreemap : Treemap page.

    Exit codes:
    - 0 : Both fields written.
    - 1 : Scan failed, or one/both fields could not be written.
#>
param(
    [string]$UltraTreeVersion = '1.0.1',
    [bool]  $FindDuplicates = $true,
    [int]   $Top = 500,
    [string]$MapDrive = $env:SystemDrive,
    [int]   $MapDepth = 6,
    [int]   $MapHeight = 600,
    [int]   $MapWidthPx = 1000,
    [int]   $MapTopFiles = 15
)

if ($env:mapDrive) { $MapDrive = $env:mapDrive }
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

#region Settings
$TreesizeField = 'treesize'                                    # NinjaOne field for UltraTree's report
$MapField = 'diskTreemap'                                      # NinjaOne field for the treemap page
$LocalReportDir = Join-Path $env:TEMP 'DiskReport'             # local copy of the treemap page
$ScanMaxDepth = 5                                              # UltraTree folder depth
$TreesizeWarnChars = 195000                                    # warn if treesize HTML exceeds this
$MapMaxChars = 150000                                          # re-render map until HTML is under this
$MinTileAreaStart = 150                                        # smallest tile area (px^2) drawn on first pass
$MinTileAreaMax = 10000                                        # stop growing the minimum tile area past this
#endregion

$invariantCulture = [Globalization.CultureInfo]::InvariantCulture
$ellipsis = [string][char]0x2026
$stopwatch = [Diagnostics.Stopwatch]::StartNew()

#region Helpers

# Human-readable size (KB/MB/GB/TB).
function Format-Size([double]$Bytes) {
    if ($Bytes -ge 1TB) { '{0:N2} TB' -f ($Bytes / 1TB) }
    elseif ($Bytes -ge 1GB) { '{0:N1} GB' -f ($Bytes / 1GB) }
    elseif ($Bytes -ge 1MB) { '{0:N0} MB' -f ($Bytes / 1MB) }
    else { '{0:N0} KB' -f ($Bytes / 1KB) }
}

# HTML-encode text.
function Enc([string]$Text) { [System.Net.WebUtility]::HtmlEncode($Text) }

# Culture-invariant number for CSS values (always '.' decimal).
function N([double]$Value) { $Value.ToString('0.##', $invariantCulture) }

# Truncate to $MaxLength chars, ending with an ellipsis.
function Cut([string]$Text, [int]$MaxLength) {
    if ($MaxLength -le 0) { return '' }
    if ($Text.Length -le $MaxLength) { return $Text }
    if ($MaxLength -le 1) { return $ellipsis }
    $Text.Substring(0, $MaxLength - 1) + $ellipsis
}

# Base colors assigned to top-level folders (cycled).
$Palette = @(@(66, 133, 244), @(234, 67, 53), @(251, 188, 5), @(52, 168, 83), @(171, 71, 188), @(0, 172, 193),
    @(255, 112, 67), @(158, 157, 36), @(92, 107, 192), @(240, 98, 146), @(38, 166, 154), @(141, 110, 99))

# Tint an RGB color toward white by fraction $Tint (capped at 0.85); returns hex.
function Get-Hex($Rgb, [double]$Tint) {
    $Tint = [math]::Min($Tint, 0.85)
    '#{0:x2}{1:x2}{2:x2}' -f [int]($Rgb[0] + (255 - $Rgb[0]) * $Tint), [int]($Rgb[1] + (255 - $Rgb[1]) * $Tint), [int]($Rgb[2] + (255 - $Rgb[2]) * $Tint)
}

# Darkened RGB as hex, used for tile borders.
function Get-Dark($Rgb) { '#{0:x2}{1:x2}{2:x2}' -f [int]($Rgb[0] * .55), [int]($Rgb[1] * .55), [int]($Rgb[2] * .55) }

# Treemap tile item. Kind: dir | file | rest (unlisted remainder) | other (grouped small tiles).
function New-TmItem($Kind, $Path, $Name, [double]$Size) {
    [pscustomobject]@{ Kind = $Kind; Path = $Path; Name = $Name; Size = $Size }
}

# Normalize 'c', 'C:', 'C:\' to 'C:'.
function ConvertTo-DriveLetter([string]$Drive) { $Drive.TrimEnd('\').TrimEnd(':').ToUpper() + ':' }

# Drive of an UltraTree item, from its Drive property or the first two chars of its Path.
function Get-ItemDrive($Item) {
    if ($Item.Drive) { ConvertTo-DriveLetter ([string]$Item.Drive) }
    elseif ($Item.Path -and ([string]$Item.Path).Length -ge 2) { ConvertTo-DriveLetter ([string]$Item.Path).Substring(0, 2) }
    else { '' }
}

# Writes a Ninja field; returns $null on success or the error text on failure.
function Set-NinjaField([string]$Name, [string]$Value) {
    try {
        $output = $Value | Ninja-Property-Set-Piped $Name 2>&1
        $errorRecord = $output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | Select-Object -First 1
        if ($errorRecord) { return "$errorRecord" }
        return $null
    } catch { return $_.Exception.Message }
}

#endregion Helpers

$MapDrive = ConvertTo-DriveLetter $MapDrive
$fieldsWritten = 0

#region 1. UltraTree scan
try {
    $moduleName = 'UltraTree'
    $installed = Get-Module -ListAvailable -Name $moduleName | Where-Object { $_.Version -eq [version]$UltraTreeVersion }
    if (-not $installed) {
        Write-Output "Installing $moduleName $UltraTreeVersion from PowerShell Gallery..."
        if (-not (Get-PackageProvider -ListAvailable -Name NuGet -ErrorAction SilentlyContinue)) {
            Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force -Confirm:$false | Out-Null
        }
        Install-Module -Name $moduleName -RequiredVersion $UltraTreeVersion -Scope AllUsers -Force -AllowClobber
    }
    Import-Module $moduleName -RequiredVersion $UltraTreeVersion -Force -ErrorAction Stop

    $scanArgs = @{ AllDrives = $true; MaxDepth = $ScanMaxDepth; Top = $Top }
    if ($FindDuplicates) { $scanArgs.FindDuplicates = $true }
    $scanResults = Get-FolderSizes @scanArgs
} catch {
    # Write the failure into both fields so stale data isn't left behind.
    $errorMessage = $_.Exception.Message
    Write-Output "UltraTree failed: $errorMessage"
    $failHtml = "<p style='color:#d9534f'>Disk scan failed on $(Get-Date -Format 'yyyy-MM-dd HH:mm'): $(Enc $errorMessage)</p>"
    $null = Set-NinjaField $TreesizeField $failHtml
    $null = Set-NinjaField $MapField $failHtml
    exit 1
}
#endregion

#region 2. treesize field (UltraTree report)
$treesizeHtml = $scanResults | ConvertTo-NinjaOneHtml
if ($treesizeHtml.Length -gt $TreesizeWarnChars) { Write-Warning "treesize HTML is $($treesizeHtml.Length) chars - may exceed the field limit." }
$fieldError = Set-NinjaField $TreesizeField $treesizeHtml
if ($fieldError) { Write-Output "Could not set '$TreesizeField': $fieldError" }
else {
    $fieldsWritten++
    Write-Output "Output is saved to Custom Field Tab Storage Information ('$TreesizeField', $($treesizeHtml.Length) chars)"
}
Write-Output "Scan complete: $($scanResults.TotalFiles) files, $($scanResults.TotalFolders) folders"
Write-Output "Access errors: $($scanResults.TotalErrorCount)"
if ($scanResults.TotalDuplicateWasted -gt 0) {
    Write-Output "Duplicate waste: $([math]::Round($scanResults.TotalDuplicateWasted / 1GB, 2)) GB"
}
#endregion

#region 3. diskTreemap field (treemap from the same results)

# Index the map drive's items by path.
$nodesByPath = @{}
foreach ($scanItem in $scanResults.Items) {
    if ((Get-ItemDrive $scanItem) -ne $MapDrive) { continue }
    $itemPath = ([string]$scanItem.Path).TrimEnd('\')
    if ($itemPath.Length -le 2 -or [double]$scanItem.SizeBytes -le 0) { continue }
    $nodesByPath[$itemPath] = [pscustomobject]@{
        Path  = $itemPath
        Name  = $itemPath.Substring($itemPath.LastIndexOf('\') + 1)
        Size  = [double]$scanItem.SizeBytes
        IsDir = [bool]$scanItem.IsDirectory
    }
}

# Parent path -> child nodes. Each item hangs under its nearest listed ancestor folder (or the drive root).
$childrenByPath = @{}
foreach ($node in $nodesByPath.Values) {
    $parentPath = $node.Path.Substring(0, $node.Path.LastIndexOf('\'))
    while ($parentPath.Length -gt 2 -and -not ($nodesByPath.ContainsKey($parentPath) -and $nodesByPath[$parentPath].IsDir)) {
        $parentPath = $parentPath.Substring(0, $parentPath.LastIndexOf('\'))
    }
    if ($parentPath.Length -le 2) { $parentPath = $MapDrive }
    if (-not $childrenByPath.ContainsKey($parentPath)) { $childrenByPath[$parentPath] = New-Object System.Collections.Generic.List[object] }
    $childrenByPath[$parentPath].Add($node)
}

# Drive totals from UltraTree DriveInfo, falling back to WMI.
$driveInfo = $scanResults.DriveInfo | Where-Object { (Get-ItemDrive $_) -eq $MapDrive } | Select-Object -First 1
if ($driveInfo) {
    $driveSizeBytes = [double]$driveInfo.TotalSize
    $usedBytes = [double]$driveInfo.UsedSpace
    $freeBytes = [double]$driveInfo.FreeSpace
} else {
    $volume = Get-CimInstance Win32_Volume -Filter "DriveLetter='$MapDrive'"
    $driveSizeBytes = [double]$volume.Capacity
    $freeBytes = [double]$volume.FreeSpace
    $usedBytes = $driveSizeBytes - $freeBytes
}
$usedPercent = if ($driveSizeBytes -gt 0) { [math]::Round($usedBytes / $driveSizeBytes * 100, 1) } else { 0 }

# Root size = used space, or the sum of top-level items if that is larger.
$topLevelSum = 0.0
if ($childrenByPath.ContainsKey($MapDrive)) { foreach ($child in $childrenByPath[$MapDrive]) { $topLevelSum += $child.Size } }
$rootSize = [math]::Max($usedBytes, $topLevelSum)

# Assign a palette color to each top-level folder, largest first.
$folderColors = @{}
$topFolders = @()
if ($childrenByPath.ContainsKey($MapDrive)) {
    $topFolders = @($childrenByPath[$MapDrive] | Where-Object { $_.IsDir } | Sort-Object Size -Descending)
    for ($i = 0; $i -lt $topFolders.Count; $i++) { $folderColors[$topFolders[$i].Path] = $Palette[$i % $Palette.Count] }
}


# Squarify: worst tile aspect ratio for a strip of total $StripArea laid along $SideLength,
# given its largest and smallest tile areas.
function Get-Worst([double]$StripArea, [double]$LargestArea, [double]$SmallestArea, [double]$SideLength) {
    $stripAreaSq = $StripArea * $StripArea
    $sideSq = $SideLength * $SideLength
    [math]::Max($sideSq * $LargestArea / $stripAreaSq, $stripAreaSq / ($sideSq * $SmallestArea))
}


# Squarify: split size-sorted $Items into strips filling a $Width x $Height rectangle.
# Each strip: IsVertical (column vs row), Thickness, Width/Height (space left before it), Tiles (Item + Length).
function Get-Strip($Items, [double]$Width, [double]$Height) {
    $totalSize = 0.0
    foreach ($entry in $Items) { $totalSize += $entry.Size }
    $scale = $Width * $Height / $totalSize
    $strips = New-Object System.Collections.Generic.List[object]
    $start = 0
    $count = $Items.Count
    while ($start -lt $count) {
        $shortSide = [math]::Min($Width, $Height)
        $firstArea = $Items[$start].Size * $scale
        $stripArea = $firstArea
        $largestArea = $firstArea
        $smallestArea = $firstArea
        $end = $start + 1
        # Keep adding items to the strip while it doesn't worsen the aspect ratio.
        while ($end -lt $count) {
            $nextArea = $Items[$end].Size * $scale
            $newSmallest = [math]::Min($smallestArea, $nextArea)
            if ((Get-Worst ($stripArea + $nextArea) $largestArea $newSmallest $shortSide) -le (Get-Worst $stripArea $largestArea $smallestArea $shortSide)) {
                $stripArea += $nextArea
                $smallestArea = $newSmallest
                $end++
            } else { break }
        }
        $isVertical = ($Width -ge $Height)
        $thickness = if ($isVertical) { $stripArea / $Height } else { $stripArea / $Width }
        $tiles = New-Object System.Collections.Generic.List[object]
        for ($k = $start; $k -lt $end; $k++) { $tiles.Add([pscustomobject]@{ Item = $Items[$k]; Length = $Items[$k].Size * $scale / $thickness }) }
        $strips.Add([pscustomobject]@{ IsVertical = $isVertical; Thickness = $thickness; Width = $Width; Height = $Height; Tiles = $tiles })
        if ($isVertical) { $Width -= $thickness } else { $Height -= $thickness }
        $start = $end
    }
    , $strips
}


# Render one tile into $mapBuilder. Folders with room are drawn with a header and recurse into Add-Layout;
# everything else is a leaf box with a label. Color lightens with depth.
function Add-Tile($Item, [string]$WidthCss, [double]$WidthPx, [double]$HeightPx, [int]$Depth, $Rgb) {
    if ($Depth -eq 1) { $Rgb = if ($Item.Kind -eq 'dir') { $folderColors[$Item.Path] } else { @(128, 128, 128) } }
    switch ($Item.Kind) {
        'other' { $fillColor = '#d4d4d4'; $borderColor = '#8a8a8a' }
        'rest' { $fillColor = Get-Hex $Rgb ([math]::Min(0.15 * $Depth, 0.6) + 0.25); $borderColor = Get-Dark $Rgb }
        'file' { $fillColor = Get-Hex $Rgb ([math]::Min(0.15 * $Depth, 0.6) + 0.35); $borderColor = Get-Dark $Rgb }
        default { $fillColor = Get-Hex $Rgb ([math]::Min(0.15 * $Depth, 0.6)); $borderColor = Get-Dark $Rgb }
    }
    $sizeText = Format-Size $Item.Size
    $label = "$($Item.Name) $sizeText"
    $maxChars = [int][math]::Floor(($WidthPx - 6) / 6.5)   # approx. chars that fit at 10px font
    $style = "box-sizing:border-box;width:$WidthCss;height:$(N $HeightPx)px;background-color:$fillColor;border:1px solid $borderColor;font-size:10px;font-family:sans-serif;color:#202020;word-break:break-all"
    $openTag = "<div style='$style'>"
    if ($Item.Kind -eq 'dir' -and $Depth -lt $MapDepth -and $childrenByPath.ContainsKey($Item.Path) -and $HeightPx -ge 44 -and $WidthPx -ge 60) {
        # Nested folder: header line, then child layout inside padding.
        [void]$mapBuilder.Append($openTag)
        [void]$mapBuilder.Append("<div style='height:13px;padding-left:2px;white-space:nowrap'>$(Enc (Cut $label $maxChars))</div>")
        [void]$mapBuilder.Append("<div style='box-sizing:border-box;height:$(N ($HeightPx - 15))px;padding:2px'>")
        Add-Layout $Item.Path ($WidthPx - 6) ($HeightPx - 19) ($Depth + 1) $Rgb
        [void]$mapBuilder.Append('</div></div>')
    } else {
        # Leaf: label on one line, or name + size on two lines if it doesn't fit; no label if tiny.
        $labelHtml = ''
        if ($WidthPx -ge 36 -and $HeightPx -ge 14) {
            if ([math]::Floor(($HeightPx - 2) / 12) -ge 2 -and $label.Length -gt $maxChars) {
                $labelHtml = "<div style='padding-left:2px'>$(Enc (Cut $Item.Name $maxChars))</div><div style='padding-left:2px'>$(Enc (Cut $sizeText $maxChars))</div>"
            } else {
                $labelHtml = "<div style='padding-left:2px;white-space:nowrap'>$(Enc (Cut $label $maxChars))</div>"
            }
        }
        [void]$mapBuilder.Append("$openTag$labelHtml</div>")
    }
}


# Lay out the children of $Path in a $Width x $Height area and append the HTML to $mapBuilder.
# Adds a 'rest' tile for unlisted space, groups tiles below $script:MinTileArea (or past 30) into one
# 'other' tile, then renders the squarified strips as nested flex divs.
function Add-Layout([string]$Path, [double]$Width, [double]$Height, [int]$Depth, $Rgb) {
    if ($Width -lt 2 -or $Height -lt 2) { return }
    $totalSize = if ($Path -eq $MapDrive) { $rootSize } else { $nodesByPath[$Path].Size }
    if ($totalSize -le 0) { return }
    $candidates = New-Object System.Collections.Generic.List[object]
    $childSum = 0.0
    if ($childrenByPath.ContainsKey($Path)) {
        foreach ($child in $childrenByPath[$Path]) {
            $childSum += $child.Size
            $kind = if ($child.IsDir) { 'dir' } else { 'file' }
            $candidates.Add((New-TmItem $kind $child.Path $child.Name $child.Size))
        }
    }
    $restSize = $totalSize - $childSum
    if ($restSize -gt 0) {
        $restName = if ($Path -eq $MapDrive) { '(smaller items, system & metadata)' } else { '(smaller items)' }
        $candidates.Add((New-TmItem 'rest' $Path $restName $restSize))
    }
    if ($childSum -gt $totalSize) { $totalSize = $childSum }
    $scale = $Width * $Height / $totalSize
    $tiles = New-Object System.Collections.Generic.List[object]
    $smallSize = 0.0
    $smallCount = 0
    foreach ($candidate in ($candidates | Sort-Object Size -Descending)) {
        if ($candidate.Size * $scale -ge $script:MinTileArea -and $tiles.Count -lt 30) { $tiles.Add($candidate) }
        else { $smallSize += $candidate.Size; $smallCount++ }
    }
    if ($smallSize -gt 0) { $tiles.Add((New-TmItem 'other' $Path "($smallCount smaller)" $smallSize)) }
    if ($tiles.Count -eq 0) { return }
    $tiles = @($tiles | Sort-Object Size -Descending)
    $strips = Get-Strip $tiles $Width $Height
    # Each non-last strip opens a container for the remaining space; $openDivs tracks how many to close.
    $openDivs = 0
    for ($stripIndex = 0; $stripIndex -lt $strips.Count; $stripIndex++) {
        $strip = $strips[$stripIndex]
        $isLast = ($stripIndex -eq $strips.Count - 1)
        if ($strip.IsVertical) {
            $columnPercent = if ($isLast) { 100 } else { $strip.Thickness / $strip.Width * 100 }
            [void]$mapBuilder.Append("<div style='display:flex;width:100%;height:$(N $strip.Height)px'><div style='width:$(N $columnPercent)%;height:$(N $strip.Height)px'>")
            foreach ($tile in $strip.Tiles) { Add-Tile $tile.Item '100%' $strip.Thickness $tile.Length $Depth $Rgb }
            [void]$mapBuilder.Append('</div>')
            if ($isLast) { [void]$mapBuilder.Append('</div>') }
            else { [void]$mapBuilder.Append("<div style='width:$(N (100 - $columnPercent))%;height:$(N $strip.Height)px'>"); $openDivs += 2 }
        } else {
            [void]$mapBuilder.Append("<div style='display:flex;width:100%;height:$(N $strip.Thickness)px'>")
            foreach ($tile in $strip.Tiles) { Add-Tile $tile.Item "$(N ($tile.Length / $strip.Width * 100))%" $tile.Length $strip.Thickness $Depth $Rgb }
            [void]$mapBuilder.Append('</div>')
            if (-not $isLast) { [void]$mapBuilder.Append("<div style='height:$(N ($strip.Height - $strip.Thickness))px'>"); $openDivs += 1 }
        }
    }
    [void]$mapBuilder.Append('</div>' * $openDivs)
}


# Render the map; if it's too large for the field, double the minimum tile area and retry.
$script:MinTileArea = $MinTileAreaStart
do {
    $mapBuilder = New-Object System.Text.StringBuilder
    [void]$mapBuilder.Append("<div style='box-sizing:border-box;width:100%;height:$($MapHeight)px;border:1px solid #606060'>")
    Add-Layout $MapDrive ($MapWidthPx - 2) ($MapHeight - 2) 1 @(128, 128, 128)
    [void]$mapBuilder.Append('</div>')
    $mapHtml = $mapBuilder.ToString()
    $script:MinTileArea *= 2
} while ($mapHtml.Length -gt $MapMaxChars -and $script:MinTileArea -le $MinTileAreaMax)

# Usage bar color: red >= 90%, amber >= 75%, otherwise blue.
$barColor = if ($usedPercent -ge 90) { '#d9534f' } elseif ($usedPercent -ge 75) { '#f0ad4e' } else { '#4285f4' }
$percentBase = if ($usedBytes -gt 0) { $usedBytes } else { $rootSize }

# Table rows: top-level folders (doubles as the color legend), file types, largest files.
$folderRows = ($topFolders | Select-Object -First 15 | ForEach-Object {
        $swatchColor = Get-Hex $folderColors[$_.Path] 0.15
        "<tr><td><span style='display:inline-block;width:10px;height:10px;background-color:$swatchColor;border:1px solid #555555'></span> $(Enc $_.Name)</td><td style='text-align:right'>$(Format-Size $_.Size)</td><td style='text-align:right'>$(N ($_.Size / $percentBase * 100))%</td></tr>"
    }) -join ''
$fileTypeRows = ($scanResults.FileTypes | Where-Object { (Get-ItemDrive $_) -eq $MapDrive } | Sort-Object { [double]$_.TotalSize } -Descending |
        Select-Object -First 12 | ForEach-Object {
            $typePercent = [double]$_.TotalSize / $percentBase * 100
            "<tr><td>$(Enc $_.Extension)</td><td style='text-align:right'>$(Format-Size $_.TotalSize)</td><td style='text-align:right'>$('{0:N0}' -f [long]$_.FileCount)</td><td style='width:90px'><div style='width:$(N ([math]::Max([double]1, $typePercent)))%;height:8px;background-color:#4285f4'></div></td></tr>"
        }) -join ''
$largestFileRows = ($nodesByPath.Values | Where-Object { -not $_.IsDir } | Sort-Object Size -Descending | Select-Object -First $MapTopFiles | ForEach-Object {
        "<tr><td style='word-break:break-all'>$(Enc (Cut $_.Path 80))</td><td style='text-align:right;white-space:nowrap'>$(Format-Size $_.Size)</td></tr>"
    }) -join ''
if (-not $largestFileRows) { $largestFileRows = "<tr><td colspan='2'>No large files listed</td></tr>" }

$mapPage = @"
<div style='font-family:sans-serif;font-size:12px'>
<h3>$MapDrive on $env:COMPUTERNAME</h3>
<p>$(Format-Size $usedBytes) used of $(Format-Size $driveSizeBytes) ($usedPercent%) &middot; $(Format-Size $freeBytes) free</p>
<p style='color:#8a8a8a;font-size:11px'>Scanned $(Get-Date -Format 'yyyy-MM-dd HH:mm') &middot; on-disk sizes; online-only cloud files and empty space in sparse files not counted</p>
<div style='display:flex;width:100%;height:12px;border:1px solid #999999;margin-bottom:8px'><div style='width:$(N $usedPercent)%;height:10px;background-color:$barColor'></div><div style='width:$(N (100 - $usedPercent))%;height:10px;background-color:#e9ecef'></div></div>
$mapHtml
<div class='row' style='margin-top:10px'>
<div class='col-lg-4'><h4>Top-level folders</h4><table style='width:100%'><tr><th>Folder</th><th>Size</th><th>%</th></tr>$folderRows</table></div>
<div class='col-lg-4'><h4>File types</h4><table style='width:100%'><tr><th>Ext</th><th>Size</th><th>Files</th><th></th></tr>$fileTypeRows</table></div>
<div class='col-lg-4'><h4>Largest files</h4><table style='width:100%'><tr><th>Path</th><th>Size</th></tr>$largestFileRows</table></div>
</div>
</div>
"@

# Save a standalone copy locally for review outside NinjaOne.
New-Item $LocalReportDir -ItemType Directory -Force | Out-Null
"<html><head><meta charset='utf-8'></head><body>$mapPage</body></html>" |
    Set-Content (Join-Path $LocalReportDir "DiskMap_$($MapDrive.TrimEnd(':')).html") -Encoding UTF8

$fieldError = Set-NinjaField $MapField $mapPage
if ($fieldError) { Write-Output "Could not set '$MapField': $fieldError" }
else { $fieldsWritten++; Write-Output "Wrote $($mapPage.Length) chars to '$MapField'." }
#endregion

Write-Output ('Done in {0:N1} min.' -f $stopwatch.Elapsed.TotalMinutes)
if ($fieldsWritten -eq 2) { exit 0 } else { Write-Output "Only $fieldsWritten of 2 fields were written."; exit 1 }
