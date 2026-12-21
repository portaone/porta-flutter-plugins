# PortaOne Flutter plugins

PortaOne's open-source Flutter and Dart packages, published to [pub.dev](https://pub.dev) under PortaOne's verified publisher. Each package lives in its own folder under `packages/`, has its own version, changelog and license, and is released on its own.

## Packages

| Package | pub.dev | Platforms | Description |
|---|---|---|---|
| [flutter_webrtc_noise_suppression](packages/flutter_webrtc_noise_suppression) | [![pub package](https://img.shields.io/pub/v/flutter_webrtc_noise_suppression.svg)](https://pub.dev/packages/flutter_webrtc_noise_suppression) | Android, iOS | Noise suppression (RNNoise) of the voice an app sends through [flutter_webrtc](https://pub.dev/packages/flutter_webrtc) |
| [device_auto_rotate](packages/device_auto_rotate) | not published yet | Android | Reads and watches the Android system auto-rotate setting; `true` on other platforms |

## Forks

Packages of others that PortaOne's apps need changed. A fork keeps the upstream package's name, is never published to pub.dev and is taken by a git dependency override. Its first commit is the upstream package as published, unchanged, so the history of its folder shows the fork's changes apart from upstream's code. A fork is not a member of the pub workspace: it keeps upstream's own lints and layout, and its README says how its checks are run.

| Package | Fork of | Platforms | What it adds |
|---|---|---|---|
| [video_player_android](packages/video_player_android) | [video_player_android](https://pub.dev/packages/video_player_android) 2.13.0 | Android | The player's own cache: what a player reads by a URL is kept under a key the app gives, so one download plays the content and keeps it |
| [video_player_avfoundation](packages/video_player_avfoundation) | [video_player_avfoundation](https://pub.dev/packages/video_player_avfoundation) 2.12.6 | iOS | The same cache on iOS |
| [v_video_compressor](packages/v_video_compressor) | [v_video_compressor](https://pub.dev/packages/v_video_compressor) 4.0.0 | Android, iOS | A video made to fit a size it is given: the asked frame, bitrates and audio on both platforms, an upright picture on iOS, no padding on Android; a thumbnail from a link |

## Repository layout

```
.github/            CI, release and repository settings
packages/<name>/    one package each: everything that ships to pub.dev stays inside its folder
pubspec.yaml        the pub workspace and the melos scripts; never published
analysis_options.yaml  the lints every package includes
```

## Requirements

Working in this repository needs Flutter 3.35 or newer (Dart 3.9): the packages are one [pub workspace](https://dart.dev/tools/pub/workspaces) (Dart 3.6 and newer), and [melos](https://melos.invertase.dev) 8, which runs the scripts below, needs Dart 3.9. What an app needs to use a package is in that package's README and pubspec.

```sh
flutter pub get          # resolves every package of the workspace at once
dart run melos analyze   # flutter analyze in every package
dart run melos format    # fails when a Dart file is not formatted
dart run melos test      # flutter test in every package that has tests
```

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md): the setup, the commit convention, adding a package and how releases are cut.

## License

Each package carries its own license, in its folder. The repository's own files are under the BSD 3-Clause license, see [LICENSE](LICENSE).
