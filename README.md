# Twinleaf

Twinleaf is a native SwiftUI document app for plotting and logging Twinleaf sensor data.

The macOS app currently targets macOS 27 or newer on Apple Silicon (the project builds arm64 only) so it can use the latest SwiftUI app and toolbar controls. The iPad app is an active port of the same document and plotting surface.

The app links against Rust for the Twinleaf hardware boundary:

- `Twinleaf`, the single Swift/Xcode app target for both macOS and iPadOS. It owns windows, `.tio` documents, plotting UI, stream selection, and RPC controls.
- `libtwinleaf_core`, a Rust library loaded dynamically on macOS and linked statically on iPad. It owns all Twinleaf device communication through `twinleaf-rust`, writes raw `.tio` packet logs, runs FPCS/FFT processing, and returns plot frames over a binary callback.
- `tio-bridge`, a Rust CLI harness that uses the same core code and remains useful for debugging outside the app.

This keeps the app native while keeping the hardware boundary in Rust, without a subprocess command bridge in the app path.

## Current Shape

- New windows open a device picker.
- The device picker can remember arbitrary Twinleaf URLs for quick reconnects, with the saved list editable in Settings.
- The left sidebar lists devices, streams, and columns that can be plotted.
- The left sidebar also lists device settings (RPCs) with readable value refreshes and simple writable calls.
- The trailing slide-over pane shows either the TIO log or an RPC terminal. The terminal follows the console on the Ethel status page: `name` reads an RPC and `name value` writes it, each command asks the device for the RPC's type through `rpc.info` before encoding the argument and decoding the reply, Tab completes names through `rpc.match` (falling back to the loaded RPC list on older firmware), and ↑/↓ recall history. Because it works from the device's own answers, hidden RPCs and RPCs missing from the sidebar list still work.
- Plotting supports one or more columns.
- Timeseries display uses the same FPCS-style min/max decimation strategy as Trendline.
- FFT display uses Welch spectral density through the Rust `welch-sde` crate on a Rust worker thread. The live spectrum is reduced to about one point per pixel using buckets with fixed frequency edges, so plotted frequencies never depend on the data; Plot Settings can turn this off to plot every bin.
- Hovering a graph reads the sample nearest the pointer into the legend. Holding Option frees the cursor from the data, so it reads the axes at the pointer itself.
- A setting shown as a slider among the graphs has detents: a drag holds its thumb at zero, and more lightly at each tick mark, with a tap on a Force Touch trackpad at each and a firmer one at zero and at the ends of the range. Holding Option frees the thumb, for a value between the marks.
- Each capture RPC (`*.capture`) that is opened plots its record in a pane of its own below the graphs, with the graphs' cursor and legend and its own Auto re-trigger. A pane can move to its own window and takes its Auto and axis choices along; closing that window stacks it again. The pane's FFT toggle shows the record's power spectral density instead, in units²/Hz on log or linear axes: a Hann-windowed periodogram of the whole record, scaled like the live FFT so its square root is that display's ASD.
- Live logging writes Twinleaf packets to a temporary `.tio` backing file. Save or Save As snapshots that backing file into the document path, so an Untitled document can begin logging immediately and keep logging through the save transition.
- Opening an existing `.tio` file starts in inspection mode: Rust parses the saved packets, stream ID 1 is selected by default, plotting is paused-only, and the toolbar scrubber moves the displayed time window through the log.
- File > Export writes the raw `.tio` log to CSV or HDF5 through Rust. CSV is available in the default Rust build; HDF5 is available when the Rust core is built with `--features hdf5`.
- File > Print (⌘P) prints the graphs the window is showing, laid out on one page in the chosen paper size and orientation. The page is always light on white, whatever theme the window uses; a popped-out graph window prints just its own graph.
- With "Share live sessions on the local network" switched on in Settings, a Mac publishes each live device session over Labcast (Bonjour `_labcast._tcp`, the sources under `Sources/Twinleaf/Labcast`): the session's metadata and every packet it receives, sample packets batched per stream. Another Mac, an iPad or a Vision Pro lists the session in Connect Device and plots and logs it through the same Rust core, fed with the received packets instead of a device. A viewed session is read-only: no RPCs are forwarded. The Vision Pro build has no device transports in its picker; it opens `.tio` documents and shared sessions.
- After connecting, the app lazily checks whether newer published firmware exists for each connected device. When an update is available, a green update button appears in the toolbar; its popover shows the installed and new versions and flashes the device with live progress. See the Notes section for the network access this involves.

## Build

The `Twinleaf.xcodeproj` project is the single source of truth. Open it in
Xcode 27 or later and run the `Twinleaf` scheme (⌘R); the app targets macOS 27,
iOS 27 and visionOS 27. The scheme's run-script phase compiles the vendored Rust core and
embeds it in the bundle, so there is nothing to build by hand.

The `Makefile` is just that same build from the command line — plain
`xcodebuild` against the shared scheme, no overrides, identical to Xcode's
Build:

```sh
make        # build the macOS app
make ios    # build for the iPad Simulator
make clean  # clean both destinations
```

Prerequisites (the same ones Xcode needs):

- The vendored Rust core submodule: `git submodule update --init --recursive`.
- A Rust toolchain (`cargo`) — install from <https://rustup.rs>. For iPad builds
  also add the device/simulator targets once:
  `rustup target add aarch64-apple-ios aarch64-apple-ios-sim`, and for
  Vision Pro builds `rustup target add aarch64-apple-visionos aarch64-apple-visionos-sim`.
- `cmake` on the PATH for the statically linked HDF5 build (`brew install
  cmake`). The macOS build compiles HDF5 from source through the `hdf5-metno`
  crate; no system HDF5 install is needed. Without HDF5 the app still streams,
  logs, inspects, and exports CSV, but HDF5 export reports that Rust was built
  without HDF5 support.

The macOS build runs `scripts/xcode-build-rust.sh` (packages
`libtwinleaf_core.dylib` into `Contents/Frameworks` and the `tio-bridge` CLI
into `Contents/MacOS`); iPadOS runs `scripts/build-ios-rust.sh` in
static-library mode and links `libtwinleaf_core.a`. Both are invoked by the
Xcode run-script phase — you do not run them directly. During development the
dylib path can be overridden with `TWINLEAF_CORE_PATH`. The iPad app declares
local-network usage because live connections use nearby Twinleaf devices or
local TIO proxies.

Both apps carry iCloud entitlements (`Packaging/Twinleaf.entitlements`,
`Packaging/TwinleafPad.entitlements`): the `iCloud.com.twinleaf.Twinleaf`
container, which shows as a public "Twinleaf" folder in iCloud Drive, and the
iCloud key-value store, through which `SettingsSync` mirrors general
preferences (not per-machine or per-device state) between a user's devices.
Signing therefore needs the iCloud capability and that container on the App ID.

## Distribution

Release goes through App Store Connect. Either archive and upload from Xcode's
Organizer (Product → Archive → Distribute App → App Store Connect), or run the
**App Store** GitHub Actions workflow (`.github/workflows/appstore.yml`), which
archives and uploads both the iOS and macOS apps for TestFlight / review. Run it
from the Actions tab, or push a version tag like `v1.2`. CI supplies a unique,
monotonically increasing `CFBundleVersion` for every upload; see the workflow
header for the required App Store Connect secrets.

## Notes

The project currently vendors `twinleaf-rust` as a Git submodule at:

```text
vendor/twinleaf-rust
```

The submodule follows the upstream `firmware-proto` branch (recorded in
`.gitmodules`). After cloning, initialize it with:

```sh
git submodule update --init --recursive
```

### Network access

After connecting to a device, the app checks in the background whether newer published firmware exists for it. The check queries the public firmware catalog at `github.com/twinleaf/twinleaf-firmware-updates` through `api.github.com`; the request identifies only the sensor model name and hardware revision. Firmware images are downloaded over HTTPS when you start an upgrade and cached under the OS cache directory (`~/Library/Caches/twinleaf/firmware` on macOS). Apart from this firmware check, the app makes no network connections other than the device and proxy URLs you configure.

## License

Twinleaf app code is licensed under Apache-2.0. See `LICENSE` for the full license text.

Vendored dependencies retain their own licenses. In particular, `vendor/twinleaf-rust` is distributed under its upstream MIT/Apache licensing.
