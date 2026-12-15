$ErrorActionPreference = 'Stop'
$cpu = (Get-ItemPropertyValue -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment' -Name PROCESSOR_ARCHITECTURE)
switch ($cpu) {
    'AMD64' {
        $arch = 'x64'
        $digest = '5a04a5fcecc63f004e1081f5c93f79d6f69ca5c8155418f83c9fcaab4406e1ef'
    }
    'ARM64' {
        $arch = 'arm64'
        $digest = 'e2f8f81fa12b3407dd8df7d2c128041e09f6a361974cb6c66b855125df8771ed'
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
    url = "https://github.com/gary23w/agent-garrett/releases/download/v1.1.58/Agent-Garrett-1.1.58-windows-$arch-setup.exe"
    checksum = $digest
    checksumType = 'sha256'
    silentArgs = '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-'
    validExitCodes = @(0, 3010)
}
Install-ChocolateyPackage @packageArgs
