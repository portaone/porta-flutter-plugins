## Unreleased

* Moved into porta-flutter-plugins from the PortaPhone app. Android build toolchain updated: Android Gradle Plugin 9.5.3, Kotlin 2.5.0, Gradle 9.9.3, Mockito 5.25.0; the example's `cupertino_icons` to ^2.0.0.
* Migrated the Android build to the built-in Kotlin of the Android Gradle Plugin 9; the package now needs Flutter 3.44 or newer (Dart 3.12), which builds it in apps with built-in Kotlin on or off.

## 0.0.1

* `DeviceAutoRotate.isEnabled` and `DeviceAutoRotate.stream`: the Android system auto-rotate setting, `true` on other platforms.
