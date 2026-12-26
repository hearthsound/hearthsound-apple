# Hearthsound for Apple platforms

The native client for [Hearthsound](https://github.com/hearthsound/hearthsound): music from your own server, on iPhone and CarPlay,
and later on Mac, Apple TV and Apple Watch.

## Requirements

- A Hearthsound server, version 0.7.2 or later
- Xcode 27.3 or later
- iOS 27 or later

## Build

1. Copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig` and enter your development team.
2. Open `Hearthsound.xcodeproj`, select the Hearthsound scheme and run.

The first build asks you to trust the OpenAPIGenerator plugin. It is Apple's
[Swift OpenAPI Generator](https://github.com/apple/swift-openapi-generator), which creates the server API client during the build.

## License

MPL-2.0. See `LICENSE`.
