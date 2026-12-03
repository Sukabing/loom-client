[CmdletBinding()]
param(
    [switch]$Uninstall,
    [string]$StartMenuPrograms = [Environment]::GetFolderPath('Programs')
)

$ErrorActionPreference = 'Stop'
$parent = [IO.Path]::GetFullPath((Join-Path $env:LOCALAPPDATA 'Programs'))
$target = Join-Path $parent 'Loom Client'
$marker = '.loom-client-install'
if (![IO.Path]::IsPathRooted($StartMenuPrograms)) {
    throw 'Windows could not locate the user Start menu.'
}
$menu = Join-Path $StartMenuPrograms 'Loom Client'
$exe = Join-Path $target 'loom.exe'
$identity = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$lock = [Threading.Mutex]::new($false, "Local\LoomClientSetup-$identity")
$locked = $false

function Assert-OwnedFolder([string]$Path) {
    if ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($Path)) -ne $parent) {
        throw "Unexpected installation directory: $Path"
    }
    $item = Get-Item -LiteralPath $Path -Force
    if (!$item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        !(Test-Path -LiteralPath (Join-Path $Path $marker) -PathType Leaf)) {
        throw "This folder is not managed by the Loom installer: $Path"
    }
}

function Assert-LoomClosed {
    if (Get-Process -Name loom -ErrorAction SilentlyContinue | Where-Object Path -eq $exe) {
        throw 'Quit Loom from the system tray, then run this script again.'
    }
}

function Remove-OwnedFolder([string]$Path) {
    Assert-OwnedFolder $Path
    Remove-Item -LiteralPath $Path -Recurse -Force
}

function Remove-MenuEntries {
    if (!(Test-Path -LiteralPath (Join-Path $menu $marker) -PathType Leaf)) { return }
    foreach ($name in 'Loom.lnk', 'Uninstall Loom.lnk') {
        $link = Join-Path $menu $name
        if (Test-Path -LiteralPath $link -PathType Leaf) {
            Remove-Item -LiteralPath $link -Force
        }
    }
    Remove-Item -LiteralPath (Join-Path $menu $marker) -Force
    if ((Test-Path -LiteralPath $menu) -and !(Get-ChildItem -LiteralPath $menu -Force)) {
        Remove-Item -LiteralPath $menu
    }
}

function Assert-MenuFolder {
    if ((Test-Path -LiteralPath $menu) -and
        ((Get-Item -LiteralPath $menu -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "The shortcut folder is a link: $menu"
    }
}

function Write-MenuEntries {
    Assert-MenuFolder
    if (!(Test-Path -LiteralPath (Join-Path $menu $marker)) -and
        ((Test-Path -LiteralPath (Join-Path $menu 'Loom.lnk')) -or
         (Test-Path -LiteralPath (Join-Path $menu 'Uninstall Loom.lnk')))) {
        throw 'A Loom Start menu shortcut already exists outside the installer.'
    }
    New-Item -ItemType Directory -Path $menu -Force | Out-Null
    New-Item -ItemType File -Path (Join-Path $menu $marker) -Force | Out-Null
    $shell = New-Object -ComObject WScript.Shell
    $launch = $shell.CreateShortcut((Join-Path $menu 'Loom.lnk'))
    $launch.TargetPath = $exe
    $launch.WorkingDirectory = $target
    $launch.Save()
    $remove = $shell.CreateShortcut((Join-Path $menu 'Uninstall Loom.lnk'))
    $remove.TargetPath = Join-Path $PSHOME 'powershell.exe'
    if (!(Test-Path -LiteralPath $remove.TargetPath)) {
        $remove.TargetPath = (Get-Command powershell.exe).Source
    }
    $remove.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' +
        (Join-Path $target 'setup.ps1') + '" -Uninstall'
    $remove.WorkingDirectory = $env:LOCALAPPDATA
    $remove.IconLocation = $exe
    $remove.Save()
}

try {
    try { $locked = $lock.WaitOne(0) } catch [Threading.AbandonedMutexException] { $locked = $true }
    if (!$locked) { throw 'Another Loom installation or removal is in progress.' }
    Assert-MenuFolder
    if ($Uninstall) {
        if (!(Test-Path -LiteralPath $target)) {
            Write-Host 'Loom is already uninstalled.'
            exit 0
        }
        Assert-OwnedFolder $target
        Assert-LoomClosed
        # The .cmd file may be running from the installed directory.
        Set-Location -LiteralPath $parent
        Remove-OwnedFolder $target
        Remove-MenuEntries
        Write-Host 'Loom was uninstalled. Your chat data and settings were kept.'
        exit 0
    }

    if ([IO.Path]::GetFullPath($PSScriptRoot) -eq $target) {
        throw 'Use install.cmd from a freshly extracted release.'
    }
    Assert-LoomClosed
    if (Test-Path -LiteralPath $target) { Assert-OwnedFolder $target }
    $required = @('loom.exe', 'flutter_windows.dll', 'sqlite3.dll', 'data/app.so', 'data/icudtl.dat',
        'install.cmd', 'uninstall.cmd', 'setup.ps1')
    foreach ($file in $required) {
        if (!(Test-Path -LiteralPath (Join-Path $PSScriptRoot $file) -PathType Leaf)) {
            throw "Missing $file. Extract the entire Windows release ZIP before installing."
        }
    }

    New-Item -ItemType Directory -Path $parent -Force | Out-Null
    $nonce = [guid]::NewGuid().ToString('N')
    $stage = Join-Path $parent ".loom-client-new-$nonce"
    $previous = Join-Path $parent ".loom-client-old-$nonce"
    $installed = $false
    New-Item -ItemType Directory -Path $stage | Out-Null
    New-Item -ItemType File -Path (Join-Path $stage $marker) | Out-Null
    try {
        $bundleFiles = @('loom.exe', 'data', 'install.cmd', 'uninstall.cmd', 'setup.ps1')
        foreach ($name in $bundleFiles) {
            Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination $stage -Recurse
        }
        Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.dll' -File |
            Copy-Item -Destination $stage
        if (Test-Path -LiteralPath $target) { Move-Item -LiteralPath $target -Destination $previous }
        Move-Item -LiteralPath $stage -Destination $target
        $installed = $true
        Write-MenuEntries
    } catch {
        if ($installed) { Remove-OwnedFolder $target }
        if (Test-Path -LiteralPath $previous) {
            Move-Item -LiteralPath $previous -Destination $target
        } elseif ($installed) {
            Remove-MenuEntries
        }
        throw
    } finally {
        if (Test-Path -LiteralPath $stage) { Remove-OwnedFolder $stage }
    }
    if (Test-Path -LiteralPath $previous) { Remove-OwnedFolder $previous }
    Write-Host 'Loom is ready. Open Loom from the Start menu.'
} catch {
    Write-Error $_ -ErrorAction Continue
    exit 1
} finally {
    if ($locked) { $lock.ReleaseMutex() }
    $lock.Dispose()
}
