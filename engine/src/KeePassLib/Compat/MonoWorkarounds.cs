// Kedge-owned replacement for upstream KeePassLib/Utility/MonoWorkarounds.cs,
// which patches WinForms behaviour under Mono. We never run on Mono/WinForms,
// so every workaround is reported as not required.
namespace KeePassLib.Utility
{
	public static class MonoWorkarounds
	{
		/// <summary>No Mono workarounds are required.</summary>
		public static bool IsRequired() { return false; }

		/// <summary>No Mono workaround (any bug ID) is required.</summary>
		public static bool IsRequired(uint uBugID) { return false; }
	}
}
