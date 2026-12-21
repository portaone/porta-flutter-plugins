# video\_player\_avfoundation

**A fork of [`video_player_avfoundation`](https://pub.dev/packages/video_player_avfoundation)
2.12.6.** It is not published to pub.dev: an app takes it with a git dependency override, under
the upstream package's name, so that `video_player` runs on it. Everything not named below is
upstream's code as published; the fork's first commit is that code unchanged, so
`git log -p -- packages/video_player_avfoundation` shows the fork's changes apart from it.

## What the fork adds: the player's own cache

What a player reads by a remote URL can be kept on the device under a key the app gives, so
that one download both plays the content and keeps it, the same content is read from the
device the next time whatever URL it then comes by (a link with a token that changes), and
whole content can be written out into a file. It knows nothing of what the content is: a
video, a sound, any file a player reads by range. The Dart API of `video_player` is unchanged.

- **Turning it on for a player.** Create the player with the request header
  `x-player-cache-key: <key>`. Its asset then gets a private URL, with nothing of the real one
  in it, and an `AVAssetResourceLoaderDelegate` that answers the player's reads from pieces kept
  on the device or by range requests of its own, keeping what it fetches. The header is never
  sent. A player without the header, or made while the cache is not open, reads as upstream's
  does.
- **The method channel `io.flutter.plugins.videoplayer/player_cache`**, the same as in the
  Android fork (`packages/video_player_android` of this repository): `open`, `state`, `fill`,
  `read`, `picture`, `save`, `complete`, `forget`, `clear`. Its README lists what each does.
- **How it is kept.** One file per run of bytes and a small index per key, in the folder given
  to `open`; a key's files are named by a hash of the key. The size bound removes whole keys,
  the one used longest ago first.
- **Fewer requests than the player asks.** A read asks the server up to the next piece kept or
  the end; its download runs on for a few megabytes after the player cancels the read and is
  then held for the next read to take up.
- A link the server refuses while playing (401, 403) reaches the app as a player error, where
  AVPlayer alone would retry and then wait.
- Nothing of a URL, a key or a file name is written to the log: counts and the domains and
  codes of errors only.

In an app:

```yaml
dependency_overrides:
  video_player_avfoundation:
    git:
      url: https://github.com/portaone/porta-flutter-plugins.git
      path: packages/video_player_avfoundation
      ref: <a tag or a commit of this repository>
```

The cache is written for iOS. The code is shared with macOS and builds there, where it was
not run.

## Checks of the fork

The cache's tests are `darwin/RunnerTests/PlayerCacheTests.swift`, beside upstream's own in the
same target:

```sh
cd example && flutter build ios --simulator --debug --config-only
cd ios && xcodebuild test -workspace Runner.xcworkspace -scheme Runner \
  -only-testing:RunnerTests -destination 'platform=iOS Simulator,name=<a simulator>'
```

This folder is not a member of the repository's pub workspace: it is upstream's package with
upstream's own lints and layout, resolved on its own (`flutter pub get` in this folder).

---

What follows is upstream's README.

The iOS and macOS implementation of [`video_player`][1].

## Usage

This package is [endorsed][2], which means you can simply use `video_player`
normally. This package will be automatically included in your app when you do,
so you do not need to add it to your `pubspec.yaml`.

However, if you `import` this package to use any of its APIs directly, you
should add it to your `pubspec.yaml` as usual.

[1]: https://pub.dev/packages/video_player
[2]: https://flutter.dev/to/endorsed-federated-plugin
