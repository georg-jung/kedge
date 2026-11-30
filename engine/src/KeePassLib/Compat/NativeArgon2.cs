// SPDX-License-Identifier: GPL-2.0-or-later
//
// Kedge: native Argon2 for Argon2Kdf. Upstream looks for a libargon2 shared
// library (KeePass's own DLL on Windows, a distribution's libargon2.so.0/.1 on
// Linux). Kedge instead links the reference libargon2 (engine/native/argon2)
// statically into every Native AOT build (engine/native/Argon2.targets), so
// this import becomes a direct call. JIT builds normally find no such library
// (unless a system libargon2 is installed, which computes the same): the call
// throws DllNotFoundException and Argon2Kdf falls back to its managed
// implementation, as upstream does.
// Wired up by the "KeePassLib patch: use Kedge's statically linked libargon2"
// commit in upstream/KeePassLib/Cryptography/KeyDerivation/Argon2Kdf.cs.
using System;
using System.Runtime.InteropServices;

namespace KeePassLib.Native
{
	internal static class NativeArgon2
	{
		[DllImport("argon2", EntryPoint = "argon2_hash", ExactSpelling = true)]
		private static extern int argon2_hash(uint t_cost, uint m_cost,
			uint parallelism, IntPtr pwd, IntPtr pwdlen, IntPtr salt,
			IntPtr saltlen, IntPtr hash, IntPtr hashlen, IntPtr encoded,
			IntPtr encodedlen, int type, uint version);

		[ThreadStatic] private static int t_cSucceeded;

		/// <summary>Successful native hashes on the calling thread, so tests
		/// can tell the native path from the managed fallback.</summary>
		internal static int SucceededOnThisThread { get { return t_cSucceeded; } }

		/// <summary><c>argon2_hash</c> from libargon2; 0 (ARGON2_OK) on success.</summary>
		internal static int Hash(uint t_cost, uint m_cost, uint parallelism,
			IntPtr pwd, IntPtr pwdlen, IntPtr salt, IntPtr saltlen, IntPtr hash,
			IntPtr hashlen, IntPtr encoded, IntPtr encodedlen, int type,
			uint version)
		{
			int r = argon2_hash(t_cost, m_cost, parallelism, pwd, pwdlen, salt,
				saltlen, hash, hashlen, encoded, encodedlen, type, version);
			if(r == 0) ++t_cSucceeded;
			return r;
		}
	}
}
