// SPDX-License-Identifier: GPL-2.0-or-later
using KeePassLib.Serialization;
using static Kedge.Engine.Tests.TestDatabases;

namespace Kedge.Engine.Tests;

/// <summary>
/// Damaged or foreign files are refused with a clear status. They are never
/// opened with partial or garbled content, which a later save would then write back.
/// </summary>
public class IntegrityTests
{
    public static IEnumerable<Func<(Kdf, uint)>> Formats()
    {
        yield return () => (Kdf.Argon2d, 0u);                        // KDBX 4.x: HMAC-SHA-256 blocks
        yield return () => (Kdf.Aes, KdbxFile.FileVersion32_3_1);    // KDBX 3.1: SHA-256 hashed blocks
    }

    [Test]
    [MethodDataSource(nameof(Formats))]
    public async Task TamperedPayloadIsRefused(Kdf kdf, uint forceVersion)
    {
        byte[] data = Save(CreateRich(Key(), kdf), forceVersion);
        using (Session.Open(data, KeyInput())) { } // the unmodified file opens

        byte[] tampered = (byte[])data.Clone();
        tampered[tampered.Length - 64] ^= 0x01; // one bit, inside the encrypted payload
        var ex = Assert.Throws<EngineException>(() => Session.Open(tampered, KeyInput()));
        await Assert.That(ex.Status).IsEqualTo(EngineStatus.Format);
    }

    /// A valid KDBX signature and version followed by garbage: the header
    /// parser's errors must map to a format error too (plain garbage fails
    /// earlier, at the signature, see RoundTripTests).
    [Test]
    [Arguments(0u)]
    [Arguments(KdbxFile.FileVersion32_3_1)]
    public async Task CorruptHeaderIsAFormatError(uint forceVersion)
    {
        byte[] valid = Save(CreateRich(Key(), forceVersion == 0 ? Kdf.Argon2d : Kdf.Aes), forceVersion);
        byte[] corrupt = new byte[4096];
        new Random(1).NextBytes(corrupt);
        Array.Copy(valid, corrupt, 12); // signature 1, signature 2, version
        var ex = Assert.Throws<EngineException>(() => Session.Open(corrupt, KeyInput()));
        await Assert.That(ex.Status).IsEqualTo(EngineStatus.Format);
    }

    [Test]
    public async Task KeePass1DatabaseIsAFormatError()
    {
        // KeePass 1.x (.kdb) signature; Kedge reads KDBX only.
        byte[] kdb = new byte[256];
        BitConverter.GetBytes(0x9AA2D903u).CopyTo(kdb, 0);
        BitConverter.GetBytes(0xB54BFB65u).CopyTo(kdb, 4);
        var ex = Assert.Throws<EngineException>(() => Session.Open(kdb, KeyInput()));
        await Assert.That(ex.Status).IsEqualTo(EngineStatus.Format);
    }
}
