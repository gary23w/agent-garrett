$ErrorActionPreference = 'Stop'
$cpu = (Get-ItemPropertyValue -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment' -Name PROCESSOR_ARCHITECTURE)
switch ($cpu) {
    'AMD64' {
        $arch = 'x64'
        $digest = '7db973ecec402dba7ed0aa979a70b67379a9dd39d0b95df5a2c2a38ce1a7764d'
    }
    'ARM64' {
        $arch = 'arm64'
        $digest = '55e06881584ff9043e9d645b94e206526a3fed2b2dfd4ed7edf599ab0d7c6a68'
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
    url = "https://github.com/gary23w/agent-garrett/releases/download/v1.1.68/Agent-Garrett-1.1.68-windows-$arch-setup.exe"
    checksum = $digest
    checksumType = 'sha256'
    silentArgs = '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-'
    validExitCodes = @(0, 3010)
}
Install-ChocolateyPackage @packageArgs
