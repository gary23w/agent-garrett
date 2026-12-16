$ErrorActionPreference = 'Stop'
$cpu = (Get-ItemPropertyValue -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment' -Name PROCESSOR_ARCHITECTURE)
switch ($cpu) {
    'AMD64' {
        $arch = 'x64'
        $digest = '34ef890db740ab2742c5461815cab43e688b4c891cfdd032cf0fd924ad98a1ab'
    }
    'ARM64' {
        $arch = 'arm64'
        $digest = '892ba4e2a594cd50c56ee0fe6d6d646dc7fe4642b39976bbe7cb27689b2b391a'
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
    url = "https://github.com/gary23w/agent-garrett/releases/download/v1.1.61/Agent-Garrett-1.1.61-windows-$arch-setup.exe"
    checksum = $digest
    checksumType = 'sha256'
    silentArgs = '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-'
    validExitCodes = @(0, 3010)
}
Install-ChocolateyPackage @packageArgs
