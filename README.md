# xharness-device-specific-runtime-repro

`xharness apple test` aborts with `FormatException: Simulator OS version is not in the expected format.` right after installing the app when the simulator uses a device-specific runtime such as `iOS-27-2-iPhone19-4`. The general runtime of the same iOS version works.

CI: [run 47401326263](https://github.com/TheCodeTraveler/xharness-device-specific-runtime-repro/actions/runs/47401326263)
Upstream issue: [dotnet/xharness#1837](https://github.com/dotnet/xharness/issues/1837)

## Repro in one command

```bash
dotnet tool install --tool-path tools Microsoft.DotNet.XHarness.CLI --version 11.0.0-prerelease.26569.1 \
  --add-source https://pkgs.dev.azure.com/dnceng/public/_packaging/dotnet-eng/nuget/v3/index.json \
  && dotnet run --project Probe -c Release -- managed-bug
```

No simulator needed: the probe loads the xharness DLLs and calls the same two members the real run uses.

| | Observed | Expected |
|---|---|---|
| `SimulatorDevice { SimRuntime = "...SimRuntime.iOS-27-2-iPhone19-4" }.OSVersion` | `iOS 27.2.iPhone19.4` | `iOS 27.2` |
| `ResultFileHandler.IsVersionSupported(OSVersion, true)` | throws `FormatException` | returns `true` |
| `xharness apple test` on that simulator | exit 71 (`GENERAL_FAILURE`), app installed, never launched | app launches |

## Versions

- Microsoft.DotNet.XHarness.CLI 11.0.0-prerelease.26569.1 (xharness `3aef03a84`, also current `main`)
- .NET SDK 11.0.100, workload set 11.0.100.1 (Microsoft.iOS.Sdk 27.2.11039)
- Xcode 27.2 (27B52) on GitHub image `xcode-27-arm64` 20261123.0387.2, which lists both runtimes: `iOS-27-2` (build 24B8117) and `iOS-27-2-iPhone19-4` (build 24B91016s)

## Cases

| Case | Host | Proves |
|---|---|---|
| `managed-bug` | ubuntu-latest | `iOS-27-2-iPhone19-4` gives `OSVersion` `iOS 27.2.iPhone19.4` and `IsVersionSupported` throws |
| `managed-control` | ubuntu-latest | `iOS-27-2` gives `iOS 27.2` and `IsVersionSupported` returns `True` |
| `simulator-bug` | xcode-27 | real `xharness apple test` on a simulator of the device-specific runtime: exit 71, `FormatException` at `ResultFileHandler.IsVersionSupported`, `deviceOsVersion` `27.2.iPhone19.4` |
| `simulator-control` | xcode-27 | same command and app on a simulator of the general runtime (iPhone 18 Pro, because the general runtime does not list the iPhone Duo): no `FormatException`, xharness passes the version check and starts the app (`Executing 'ReproApp'` in the Debug log), `deviceOsVersion` `27.2` |

Each case fails if it did not run or its marker is missing. The workflow is green only when both bug cases show the bug and both control cases are clean; the job summaries list expected against observed per case. The simulator cases build an empty `dotnet new ios` app, which is not a test runner, so the control case ends with a non-zero xharness exit (recorded in its summary); it asserts no `FormatException`, a clean version and the `Executing 'ReproApp'` line, which xharness logs right after the version check. The bug case must not have that line: the app was installed and never launched. The bug case uses the iPhone Duo. The general `27.2` runtime does not list it, so the control uses an iPhone 18 Pro (the job summary lists both). xharness derives `OSVersion` from the runtime alone, as the managed cases show.

There is no fix case: the fix belongs in xharness (user code cannot change how it derives `OSVersion`). The only user-side workaround is to choose a simulator on the general runtime.

## Root cause

- [`SimulatorDevice.OSVersion`](https://github.com/dotnet/xharness/blob/3aef03a84ca48d693e99157858c6d5d1f0b9ee57/src/Microsoft.DotNet.XHarness.iOS.Shared/Hardware/SimulatorDevice.cs#L40-L47) turns the runtime identifier into `iOS 27.2.iPhone19.4` and keeps the device suffix.
- [`ResultFileHandler.IsVersionSupported`](https://github.com/dotnet/xharness/blob/3aef03a84ca48d693e99157858c6d5d1f0b9ee57/src/Microsoft.DotNet.XHarness.iOS.Shared/ResultFileHandler.cs#L35-L49) runs `Version.TryParse("27.2.iPhone19.4")`, which fails, and throws. [`AppTester.TestApp`](https://github.com/dotnet/xharness/blob/3aef03a84ca48d693e99157858c6d5d1f0b9ee57/src/Microsoft.DotNet.XHarness.Apple/AppOperations/AppTester.cs#L224) calls it before launching the app.

## Recommended fix

Keep only the numeric version parts in `SimulatorDevice.OSVersion`, and add `iOS-27-2-iPhone19-4` to `SimulatorDeviceTest.OSVersionTest`. The issue has the tested diff.

## License

MIT, see [LICENSE](LICENSE).
