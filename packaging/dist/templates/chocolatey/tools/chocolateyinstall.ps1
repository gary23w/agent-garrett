$ErrorActionPreference = 'Stop'
$cpu = (Get-ItemPropertyValue -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment' -Name PROCESSOR_ARCHITECTURE)
switch ($cpu) {
    'AMD64' {
        $arch = 'x64'
        $digest = '375bbb93b9875f84bab04ee7089f5078a98fd734666dc6bbe744057f6db1ef22'
    }
    'ARM64' {
        $arch = 'arm64'
        $digest = '4a6d4d03f5b69d4fa6f0a81a52da96894867a045c79297e9291d5405fabe87ed'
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
    url = "https://github.com/gary23w/agent-garrett/releases/download/v1.1.59/Agent-Garrett-1.1.59-windows-$arch-setup.exe"
    checksum = $digest
    checksumType = 'sha256'
    silentArgs = '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-'
    validExitCodes = @(0, 3010)
}
Install-ChocolateyPackage @packageArgs
