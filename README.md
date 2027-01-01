# ReiNeo

RayNeo iO 用の swift 製 [RayNeo AI](https://apps.apple.com/jp/app/rayneo-ai/id6757910500) 代替アプリ。

> [!NOTE]
> This is an unofficial project and is not affiliated with, endorsed by, or connected to RayNeo.

## Requirements

- RayNeo iO
- iPhone (iOS 26+)
- Xcode

## Usage

1. [署名用の `Config/Local.xcconfig`](docs/development.md#ビルドと署名) を作成し、`DEVELOPMENT_TEAM` に Personal Team の ID を指定する。
2. RayNeo にサインインする場合は、[`.env.example`](.env.example) を `.env` にコピーし、[クラウド用の設定](docs/development.md#クラウド用の設定)を済ませる。
3. デベロッパモードを有効にした iPhone を Mac に接続する。Xcode で `ReiNeo.xcodeproj` を開き、`ReiNeo` スキームを実機で実行する。
4. グラスのつるを畳み、青いランプが点滅するまで右側のクラウンを約 5 秒長押しする。
5. iPhone の Bluetooth をオンにし、ReiNeo の **Glasses** → **Find Nearby Glasses** でグラスを選ぶ。**Connected** と表示されたら登録完了。

## Features

RayNeo AI と基本的に互換性があり、次の独自機能も備える。

- [Mac Link](docs/development.md#mac-link): Mac と iPhone を Tailscale 経由で接続し、リモートでグラスに接続や、ログの取得が可能。
- 一部サインイン不要: グラスの登録・設定変更・録音ができる。今後外部API対応予定。

## Documentation

- [アプリ仕様](docs/spec.md)
- [アプリ設計](docs/architecture.md)
- [開発手順](docs/development.md)
- [検証基準](docs/verification.md)

## License

[MIT](LICENSE)
