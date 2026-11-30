// Upstream's Properties/AssemblyInfo.cs is compiled and GenerateAssemblyInfo is
// off, so the MSBuild <InternalsVisibleTo> item would emit nothing. Declare the
// attributes directly instead.
using System.Runtime.CompilerServices;

[assembly: InternalsVisibleTo("Kedge.Engine")]
[assembly: InternalsVisibleTo("Kedge.Engine.Tests")]
