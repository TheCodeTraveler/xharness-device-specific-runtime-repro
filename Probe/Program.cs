using System.Reflection;
using System.Text.Json;
using Microsoft.DotNet.XHarness.Common.Logging;
using Microsoft.DotNet.XHarness.iOS.Shared;
using Microsoft.DotNet.XHarness.iOS.Shared.Execution;
using Microsoft.DotNet.XHarness.iOS.Shared.Hardware;

const string RuntimePrefix = "com.apple.CoreSimulator.SimRuntime.";

var leg = args.Length > 0 ? args[0] : "";
var (runtimeIdentifier, expectedOsVersion, expectThrow) = leg switch
{
    "managed-bug" => (RuntimePrefix + "iOS-27-2-iPhone19-4", "iOS 27.2.iPhone19.4", true),
    "managed-control" => (RuntimePrefix + "iOS-27-2", "iOS 27.2", false),
    _ => throw new ArgumentException("Pass managed-bug or managed-control.")
};

var processManager = DispatchProxy.Create<IMlaunchProcessManager, UnusedDependency>();
var log = DispatchProxy.Create<IFileBackedLog, UnusedDependency>();
var tccDatabase = DispatchProxy.Create<ITCCDatabase, UnusedDependency>();

var device = new SimulatorDevice(processManager, tccDatabase) { SimRuntime = runtimeIdentifier };
var observedOsVersion = device.OSVersion;

string observedOutcome;
try
{
    var isSupported = new ResultFileHandler(processManager, log).IsVersionSupported(observedOsVersion, isSimulator: true);
    observedOutcome = $"returned {isSupported}";
}
catch (FormatException exception)
{
    observedOutcome = $"FormatException: {exception.Message}";
}

var threw = observedOutcome.StartsWith("FormatException: Simulator OS version is not in the expected format.", StringComparison.Ordinal);
var outcomeMatches = expectThrow ? threw : observedOutcome == "returned True";
var passed = observedOsVersion == expectedOsVersion && outcomeMatches;
var observed = $"SimRuntime={runtimeIdentifier}; OSVersion=\"{observedOsVersion}\"; IsVersionSupported {observedOutcome}";

var resultDirectory = Path.Combine("results", leg);
Directory.CreateDirectory(resultDirectory);
File.WriteAllText(Path.Combine(resultDirectory, "results.json"), JsonSerializer.Serialize(new { leg, passed, observed }));
File.WriteAllText(Path.Combine(resultDirectory, "summary.txt"), observed + Environment.NewLine);

Console.WriteLine($"PROBE_RESULT leg={leg} passed={passed} {observed}");
return passed ? 0 : 1;

public class UnusedDependency : DispatchProxy
{
    protected override object? Invoke(MethodInfo? targetMethod, object?[]? args) => null;
}
