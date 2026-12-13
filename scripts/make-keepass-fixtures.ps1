# Derives test fixtures from databases made by hand in the KeePass GUI, using the
# official KeePass.exe (not the KeePassLib in engine/upstream).
#
#   powershell.exe -ExecutionPolicy Bypass -File scripts/make-keepass-fixtures.ps1
#
# Needs Windows PowerShell 5.1: KeePass.exe is a .NET Framework assembly.
# Reads the hand-made databases in engine/tests/fixtures and writes the content of each
# as KeePass itself exports it (.xml). Saves copies of kp262-gui.kdbx with other KDFs,
# ciphers and keys.
# Salts and IVs are random, so the saved copies differ on each run, and so does SettingsChanged
# in kp262-kdbx31.xml (KeePass sets it when loading a KDBX 3.1 file). Commit the result; don't
# regenerate it in CI. See engine/tests/fixtures/README.md.
$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSEdition -eq 'Core') { throw 'Run this with Windows PowerShell 5.1 (powershell.exe), not pwsh.' }

$version = '2.62'
# From https://keepass.info/integrity.html
$sha256 = '49B008E4CA9E9DB9CB22E1173EC0F7676235B5309D7B47213CF81010CD1BBEED'

$root = Split-Path $PSScriptRoot
$fixtures = Join-Path $root 'engine\tests\fixtures'
$work = Join-Path $root 'build\keepass-fixtures'
$zip = Join-Path $work "download\KeePass-$version.zip"
$app = Join-Path $work "KeePass-$version"

New-Item -ItemType Directory -Force (Split-Path $zip) | Out-Null
if (-not (Test-Path $zip)) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    # Without a browser's user agent, SourceForge redirects straight to the file.
    Invoke-WebRequest -UseBasicParsing -UserAgent 'curl' -OutFile $zip `
        "https://sourceforge.net/projects/keepass/files/KeePass%202.x/$version/KeePass-$version.zip/download"
}
$actual = (Get-FileHash $zip -Algorithm SHA256).Hash
if ($actual -ne $sha256) {
    Remove-Item $zip # so that the next run downloads it again
    throw "SHA-256 mismatch for ${zip}: got $actual"
}
if (Test-Path $app) { Remove-Item $app -Recurse -Force }
Expand-Archive $zip $app

[Reflection.Assembly]::LoadFrom((Join-Path $app 'KeePass.exe')) | Out-Null

function New-Key([string]$Password, [string]$KeyFile) {
    $key = New-Object KeePassLib.Keys.CompositeKey
    if ($Password) { $key.AddUserKey((New-Object KeePassLib.Keys.KcpPassword $Password)) }
    if ($KeyFile) { $key.AddUserKey((New-Object KeePassLib.Keys.KcpKeyFile (Join-Path $fixtures $KeyFile))) }
    return $key
}

function Open-Database([string]$Path, $Key) {
    $db = New-Object KeePassLib.PwDatabase
    $db.Open([KeePassLib.Serialization.IOConnectionInfo]::FromPath($Path), $Key, $null)
    return $db
}

function Export-Xml($Database) {
    $stream = New-Object IO.MemoryStream
    $kdbx = New-Object KeePassLib.Serialization.KdbxFile $Database
    $kdbx.Save($stream, $null, [KeePassLib.Serialization.KdbxFormat]::PlainXml, $null)
    return , $stream.ToArray()
}

function New-Variant([string]$File, [string]$Kdf, $Cipher, [string]$Password, [string]$KeyFile) {
    $db = Open-Database (Join-Path $fixtures 'kp262-gui.kdbx') (New-Key 'test')
    $engine = [KeePassLib.Cryptography.KeyDerivation.KdfPool]::Engines | Where-Object { $_.Name -eq $Kdf }
    if (-not $engine) { throw "KDF not found: $Kdf" }
    $db.KdfParameters = $engine.GetDefaultParameters()
    if ($Cipher) { $db.DataCipherUuid = $Cipher.CipherUuid }
    $db.MasterKey = New-Key $Password $KeyFile
    $temp = Join-Path $work $File
    $db.SaveAs([KeePassLib.Serialization.IOConnectionInfo]::FromPath($temp), $false, $null)

    # Only the encryption may differ: the expected XML is shared by all variants.
    $xml = Export-Xml (Open-Database $temp (New-Key $Password $KeyFile))
    if ([Convert]::ToBase64String($xml) -cne $expected) { throw "$File doesn't have the content of kp262-gui.kdbx" }
    Move-Item $temp (Join-Path $fixtures $File) -Force
    Write-Output "$File ($Kdf)"
}

foreach ($name in 'kp262-gui', 'kp262-kdbx40', 'kp262-kdbx31') {
    $xml = Export-Xml (Open-Database (Join-Path $fixtures "$name.kdbx") (New-Key 'test'))
    [IO.File]::WriteAllBytes((Join-Path $fixtures "$name.xml"), $xml)
}
$expected = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $fixtures 'kp262-gui.xml')))

$keyx = Join-Path $fixtures 'kp262-argon2id-keyfile.keyx'
if (-not (Test-Path $keyx)) { [KeePassLib.Keys.KcpKeyFile]::Create($keyx, $null) | Out-Null }
$legacy = Join-Path $fixtures 'kp262-keyfile-only.key'
if (-not (Test-Path $legacy)) {
    $bytes = [KeePassLib.Cryptography.CryptoRandom]::Instance.GetRandomBytes(32)
    $bytes[0] = 0 # GitHub ignores .gitattributes in diffs and takes a file without a NUL for text
    [IO.File]::WriteAllBytes($legacy, $bytes)
}

$chaCha20 = New-Object KeePassLib.Cryptography.Cipher.ChaCha20Engine
New-Variant 'kp262-argon2d.kdbx' 'Argon2d' $null 'test'
New-Variant 'kp262-aes-chacha.kdbx' 'AES-KDF' $chaCha20 'test'
New-Variant 'kp262-argon2id-keyfile.kdbx' 'Argon2id' $null 'test' 'kp262-argon2id-keyfile.keyx'
New-Variant 'kp262-keyfile-only.kdbx' 'Argon2d' $null $null 'kp262-keyfile-only.key'
