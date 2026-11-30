# Test fixtures

These are databases created by **KeePass for Windows**, not by KeePassLib in our own tests. They are the ground truth for "Kedge doesn't lose data that KeePass wrote". Every file listed in `fixtures.json` goes through the round-trip test (`RoundTripTests.WindowsFixturesRoundTrip`). Merge fixtures will follow.

```json
[
  { "file": "kp262-kdbx41-argon2d.kdbx", "password": "test", "keyFile": null, "createdBy": "KeePass 2.62 (Windows)" }
]
```

## Wanted

Create each of these in KeePass for Windows with throwaway passwords. Never use real data.

| File | How to create it |
|---|---|
| `kp262-kdbx41-argon2d.kdbx` | Default new database. Add groups, entries with all standard fields, a custom protected field, an attachment, a custom icon, tags, expiry, colors, auto-type associations, a few history versions, a recycled entry. |
| `kp262-kdbx40-aes-chacha.kdbx` | Database settings: AES-KDF, ChaCha20 cipher |
| `kp262-argon2id-keyfile.kdbx` + `.keyx` | Password plus a new key file (XML v2.0) |
| `kp2xx-kdbx31.kdbx` | Saved by an older KeePass (≤ 2.34) or via *Export → KeePass KDBX (2.34)* |
| `kp262-plugin-customdata.kdbx` | A plugin that writes `CustomData`, e.g. KeeAgent or KeePassRPC |
| `kp262-keyfile-only.kdbx` + `.key` | Key file only, no password, legacy 32-byte or hex key file |
