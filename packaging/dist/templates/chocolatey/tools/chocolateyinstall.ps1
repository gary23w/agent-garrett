$ErrorActionPreference = 'Stop'
$cpu = (Get-ItemPropertyValue -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment' -Name PROCESSOR_ARCHITECTURE)
switch ($cpu) {
    'AMD64' {
        $arch = 'x64'
        $digest = '3736a73ea6f8c1f1839f23666c82d4309d687f315473c22daa25b078d45d8263'
    }
    'ARM64' {
        $arch = 'arm64'
        $digest = '6ae6bf886fee16186394cf6e3ef1078be603eab5e2ba60558daa96df995fd0bf'
    }
    default { throw 'Agent Garrett requires an x64 or ARM64 device.' }
}
$key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\{A5B0F04F-B3A5-4E11-AE75-E9AEFA19450C}_is1'
if ((Test-Path -LiteralPath $key) -and !$env:ChocolateyPreviousPackageVersion) {
    throw 'A standalone Agent Garrett installation already exists. Update it with its original installer, or back up your data and uninstall it first.'
}
$packageArgs = @{
    packageName = $env:ChocolateyPackageName
    fileType = 'exe'
    url = "https://github.com/gary23w/agent-garrett/releases/download/v1.1.53/Agent-Garrett-1.1.53-windows-$arch-setup.exe"
    checksum = $digest
    checksumType = 'sha256'
    silentArgs = '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-'
    validExitCodes = @(0, 3010)
}
Install-ChocolateyPackage @packageArgs
