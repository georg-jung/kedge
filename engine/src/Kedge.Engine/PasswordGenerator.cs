// SPDX-License-Identifier: GPL-2.0-or-later
using KeePassLib.Cryptography.PasswordGenerator;
using KeePassLib.Security;

namespace Kedge.Engine;

/// <summary>
/// KeePass's character-set generator (PwGenerator), with the options Kedge
/// offers. Like KeePass, it doesn't force one character of each kind.
/// </summary>
public static class PasswordGenerator
{
    public const int MaxLength = 1024;

    /// <summary>The password as UTF-8; the caller wipes it.</summary>
    public static byte[] Generate(PasswordProfileDto p)
    {
        if (p.Length < 1 || p.Length > MaxLength)
            throw new EngineException(EngineStatus.Argument, $"The length must be 1 to {MaxLength}.");
        var chars = new PwCharSet();
        if (p.Upper) chars.Add(PwCharSet.UpperCase);
        if (p.Lower) chars.Add(PwCharSet.LowerCase);
        if (p.Digits) chars.Add(PwCharSet.Digits);
        if (p.Special) chars.Add(PwCharSet.PrintableAsciiSpecial);
        var profile = new PwProfile
        {
            GeneratorType = PasswordGeneratorType.CharSet,
            Length = (uint)p.Length,
            CharSet = chars,
            ExcludeLookAlike = p.ExcludeLookAlike,
        };
        PwgError error = PwGenerator.Generate(out ProtectedString password, profile, null, null);
        if (error == PwgError.TooFewCharacters)
            throw new EngineException(EngineStatus.Argument, "Choose at least one kind of character.");
        if (error != PwgError.Success)
            throw new EngineException(EngineStatus.Internal, "The password generator failed: " + error + ".");
        return password.ReadUtf8();
    }
}
