# Test fixtures

These are databases created by **KeePass for Windows**, not by KeePassLib in our own tests. They are the ground truth for "Kedge doesn't lose data that KeePass wrote". Every file listed in `fixtures.json` goes through the round-trip test (`RoundTripTests.WindowsFixturesRoundTrip`). Merge fixtures will follow.

```json
[
  { "file": "kp262-gui.kdbx", "password": "test", "keyFile": null, "expected": "kp262-gui.xml", "createdBy": "KeePass 2.62 (Windows), by hand in the GUI" }
]
```

`expected` is the content as KeePass itself exports it ("KeePass XML (2.x)"). The test compares with that file, because comparing two reads by Kedge's KeePassLib wouldn't show what it drops when reading. The export has no encryption settings, so the test also checks that saving keeps the cipher, the compression and the KDF parameters.

| File | How it was made |
|---|---|
| `kp262-gui.kdbx` | By hand in the KeePass GUI, in Windows Sandbox. A new database with default settings (KDBX 4.1, AES-KDF, AES) and KeePass's sample entries, plus a name, description, default user name and color, a nested group, a group tag, and an entry with tags, colors, an override URL, a custom icon, attachments, custom fields, expiry, an auto-type association and history. One entry is in the recycle bin, one is deleted permanently. (Its root group is called `kp262-kdbx41-argon2d` after its first file name; it uses AES-KDF.) |
| `kp262-kdbx40.kdbx` | By hand in the GUI: a new database with one more entry. No group tag or custom icon, so KeePass writes KDBX 4.0. |
| `kp262-kdbx31.kdbx` | By hand in the GUI: `kp262-gui.kdbx` via *Export → KeePass KDBX (2.34)*. The format can't hold the group tag, the icon name and the previous parent group, so KeePass leaves them out. |
| `kp262-gui.xml`, `kp262-kdbx40.xml`, `kp262-kdbx31.xml` | Their content, exported by the script |
| `kp262-argon2d.kdbx` | Script: Argon2d |
| `kp262-aes-chacha.kdbx` | Script: AES-KDF, ChaCha20 |
| `kp262-argon2id-keyfile.kdbx` + `.keyx` | Script: Argon2id, password plus a key file (XML v2.0) |
| `kp262-keyfile-only.kdbx` + `.key` | Script: Argon2d, a 32-byte key file and no password |

The script is `scripts/make-keepass-fixtures.ps1` (Windows PowerShell 5.1). It loads the official `KeePass.exe`, exports the hand-made databases as XML, and saves `kp262-gui.kdbx` with other encryption settings, so the content is always what the GUI wrote. Run it again after changing a hand-made database, and commit the result.

## Wanted

Create this in KeePass for Windows with throwaway passwords. Never use real data.

| File | How to create it |
|---|---|
| `kp262-plugin-customdata.kdbx` | A plugin that writes `CustomData`, e.g. KeeAgent or KeePassRPC |
