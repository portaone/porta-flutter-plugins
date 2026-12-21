# video\_player\_android

**A fork of [`video_player_android`](https://pub.dev/packages/video_player_android) 2.13.0.** It
is not published to pub.dev: an app takes it with a git dependency override, under the
upstream package's name, so that `video_player` runs on it. Everything not named below is
upstream's code as published; the fork's first commit is that code unchanged, so
`git log -p -- packages/video_player_android` shows the fork's changes apart from it.

## What the fork adds: the player's own cache

What a player reads by a remote URL can be kept on the device under a key the app gives, so
that one download both plays the content and keeps it, the same content is read from the
device the next time whatever URL it then comes by (a link with a token that changes), and
whole content can be written out into a file. It knows nothing of what the content is: a
video, a sound, any file a player reads by range. The Dart API of `video_player` is unchanged.

- **Turning it on for a player.** Create the player with the request header
  `x-player-cache-key: <key>`. The player then reads through a Media3 `SimpleCache` under that
  key. The header is taken off before any request is sent. A player without the header reads as
  upstream's does.
- **The method channel `io.flutter.plugins.videoplayer/player_cache`:**
  - `open` (`directory`, `maxBytes`): opens the cache in a folder, bounded; past the bound what
    was used longest ago goes;
  - `state` (`key`): the length of the content, -1 while no answer has told it, and how many of
    its bytes are kept;
  - `fill` (`key`, `url`, `position`, `length`): fetches by range what is missing of a range,
    and answers whether the range is kept;
  - `read` (`key`, `position`, `length`, optionally `url`): bytes of the content through the
    cache, 16 MB at most;
  - `picture` (`key`, `path`, `url`, `maxSide`, `timeMs`): a JPEG still of content that has a
    picture, taken by the platform's retriever reading through the cache, so the bytes it needs
    are the bytes a player then starts from;
  - `save` (`key`, `path`, optionally `url`): writes the whole content into a file, from the
    cache, fetching what is missing only when a URL is given; no file is left on failure;
  - `complete`: the keys kept whole;
  - `forget` (`keys`) and `clear`: remove keys, or all; work in flight for what was removed
    keeps nothing.
- Nothing of a URL, a key or a file name is written to the log: counts, offsets and the types
  of errors only.

In an app:

```yaml
dependency_overrides:
  video_player_android:
    git:
      url: https://github.com/portaone/porta-flutter-plugins.git
      path: packages/video_player_android
      ref: <a tag or a commit of this repository>
```

The iOS side of the same cache is `packages/video_player_avfoundation` of this repository.

## Checks of the fork

The cache's tests are `android/src/test/kotlin/io/flutter/plugins/videoplayer/PlayerCacheTest.kt`
(Robolectric), beside upstream's own under `android/src/test/java`. They run with Gradle from
the `android` folder of an app that depends on the package:

```sh
./gradlew :video_player_android:testDebugUnitTest
```

This folder is not a member of the repository's pub workspace: it is upstream's package with
upstream's own lints and layout, resolved on its own (`flutter pub get` in this folder).

---

What follows is upstream's README.

The Android implementation of [`video_player`][1].

## Usage

This package is [endorsed][2], which means you can simply use `video_player`
normally. This package will be automatically included in your app when you do,
so you do not need to add it to your `pubspec.yaml`.

However, if you `import` this package to use any of its APIs directly, you
should add it to your `pubspec.yaml` as usual.

## Known issues

Using `VideoViewType.platformView` is not currently recommended on Android due to a known [issue][3] affecting platform views on Android.

[1]: https://pub.dev/packages/video_player
[2]: https://flutter.dev/to/endorsed-federated-plugin
[3]: https://github.com/flutter/flutter/issues/164899
