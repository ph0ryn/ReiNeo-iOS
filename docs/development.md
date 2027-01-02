# ReiNeo の開発手順

## ビルドと署名

iOS 26 以降の iPhone に対応する。開発環境の例は Xcode 27.3 と Swift 6.4。`ReiNeoKit` は Swift Package Manager のローカルパッケージで、Mac のコマンドラインツールとテストには macOS 26 以降を使う。

1. `ReiNeo.xcodeproj` を Xcode で開く。スキームは `ReiNeo` を選ぶ。
2. 実機に入れるときは、Xcode に登録した Personal Team の ID を `Config/Local.xcconfig` に設定する。必要に応じて一意の Bundle ID を同じファイルで指定する。既存の登録を使う端末では Bundle ID と署名チームを維持する。変更すると以前のアプリの Keychain 項目を読めなくなる場合がある。
3. RayNeo へのサインインや[ファームウェアの更新](spec.md#ファームウェアの更新)には、ビルド前に[クラウド用の設定](#クラウド用の設定)を用意する。更新の照会にサインインは必要ない。設定がなくても、グラスの登録やオフラインの操作はできる。
4. iPhone でデベロッパモードを有効にして接続し、実行先に選んで Run する。通常の操作に Mac は必要ない。開発用の署名が期限を迎えたら同じ設定で再ビルドする。

`Config/Local.xcconfig` の記入例は次のとおり。このファイルは Git の管理対象に含めない。

```xcconfig
DEVELOPMENT_TEAM = YOUR_TEAM_ID
```

### クラウド用の設定

リポジトリのルートで [`.env.example`](../.env.example) を `.env` にコピーする。

```sh
cp -n .env.example .env
```

地域照会（`ACCOUNT`）、地域別 API（`API`）、音声接続（`VOICE`）のそれぞれに、利用許可のある `APP_ID` と `APP_KEY` を記入する。6 項目をすべて埋めてからビルドする。変更したときはビルドし直す。

`.env` は Git の管理対象外。Xcode がビルド設定として読み取り、6 項目を iPhone アプリの `Info.plist` に書き込む。アプリから値を読み取れるので、個人のメールアドレス、パスワード、トークンは入れない。

## 自動テスト

Mac でリポジトリのルートから [`ReiNeoKit` のテスト](verification.md#自動テスト)とアプリのリリースビルドを実行する。

```sh
swift test --package-path ReiNeoKit
swift test -c release --package-path ReiNeoKit
xcodebuild -project ReiNeo.xcodeproj -scheme ReiNeo \
  -configuration Release -destination 'generic/platform=iOS' build
```

画面テストには、グラスが未登録で Mac Link が未設定のテスト用 iPhone を使う。RayNeo アカウントからサインアウトし、ReiNeo に会話履歴、録音、通信ログが残っていないことを確認する。`DEVICE_ID` は Xcode に表示される端末の識別子、`YOUR_TEAM_ID` は[署名に使うチームの ID](#ビルドと署名) に置き換える。

```sh
xcodebuild -project ReiNeo.xcodeproj -scheme ReiNeo \
  -destination 'platform=iOS,id=DEVICE_ID' \
  -parallel-testing-enabled NO DEVELOPMENT_TEAM=YOUR_TEAM_ID test
```

## iPhone の初期設定

1. 「Glasses」→「Find Nearby Glasses」でグラスを選ぶ。iOS のペアリングが求められたら表示された機器を確認する。登録済みの場合はグラスを開いて「Connection Details」で接続を確認する。
2. 「Settings」→「RayNeo Account」を開き、海外版アカウントのメールアドレスとパスワードでログインする。「Settings」に戻り、「Voice Language」で認識言語を選ぶ。
3. グラスのマイクをオンにして、使いたい機能を開始する。Life Log を使う場合は「Apps」→「Life Log」で「Life Log on Glasses」をオンにする。iPhone に保存する録音はログインせずに使える。
4. 設定変更後はグラスからの読み戻しを待つ。確認できない場合は「Refresh」で状態を取得し直し、意図した値か確認する。

### ロック中の BLE 自動復元を確認する

1. 「Connection Details」で BLE が「Verified」、iOS のアクセサリ管理に追加済みであることを確かめる。録音、案内、通信や保存の処理が終わってから iPhone をロックする。再起動直後なら先に一度ロックを解除する。
2. `xcrun devicectl device info processes --device DEVICE` で `ReiNeo.app/ReiNeo` のプロセス番号を記録する。`DEVICE` は `xcrun devicectl list devices` の対象機器で置き換える。
3. 試験中の ReiNeo だけを `xcrun devicectl device process terminate --device DEVICE --pid PID --kill --wait` で終了し、前の番号のプロセスが消えたことを確認する。`PID` には直前に確認した番号を使う。
4. ReiNeo を起動する操作はせずに Bluetooth の通知を待つ。手順 2 で新しい番号を確認してから ReiNeo を開き、「Connection Details」→「Connection Activity」で `Bluetooth restored` と `Glasses authenticated` を確認する。画面を開く前にプロセスを確認できなければ自動起動の成否は判定できない。

[iOS の再起動条件](https://developer.apple.com/documentation/technotes/tn3115-bluetooth-state-restoration-app-relaunch-rules)には待機中の Bluetooth 操作と対応するイベントが含まれる。強制終了の方法、Bluetooth 設定の変更、再起動後のロック解除の有無で条件が変わる。

## カレンダーを同期する

1. iPhone の「カレンダー」で同期したい予定が見えることを確認する。Google や Microsoft のカレンダーも iPhone に登録しておく。
2. グラスを接続し、「Settings」→「Schedule」→「Sync Calendars」をオンにする。予定を読み取るには [iOS のカレンダーへのフルアクセス](https://developer.apple.com/documentation/eventkit/accessing-the-event-store)が必要。
3. 同期したいカレンダーを選ぶ。「Include Titles」で予定名、「Include Locations」で場所を送るかどうかを決め、「Start Sync」を押す。グラス側の予定は選んだカレンダーの当日と翌日の予定で置き換わる。
4. 「Glasses」→「Dashboard」で「Schedule」を追加し、グラスの表示を確認する。設定を変えるには「Settings」→「Schedule」→「Calendars」を開く。

実機で更新を確認する際は、予定一覧を置き換えてよいテスト用のグラスとカレンダーを使う。「Schedule」を閉じ、iPhone のカレンダーで予定を追加、変更、削除する。操作ごとにレンズ上の表示と「On Your Glasses」の読み戻しを照合する。最後の予定を削除した場合と、切断中に変更してから再接続した場合も確認する。

## Muse の接続

1. 登録済みの対応機を接続し、「Apps」→「Muse」で「iPhone Relay」と、グラスが報告する「SDK Token」「Muse App」の状態を確認する。
2. トークンが未設定なら「Enter SDK Token」から本人の [Muse SDK トークン](https://gadgets.muse.ai/settings/sdk-tokens)を入力して保存する。既存のトークンはそのまま使える。「Share Logs」がオンの場合、入力したトークンも通信ログに記録され、ペアリング済みの Mac から取得できる。
3. 未ペアリングなら「Start Pairing」を押す。Muse アプリの「Settings」→「Devices」で該当する「MuseGadget」を追加する。ネットワーク選択では「RayNeo Phone Network」を選ぶ。ReiNeo に戻り「Paired」を確認する。解除は Muse アプリで行う。
4. 音声入力も使う場合は、RayNeo へのサインインと「Voice Language」を確認し、グラスから入力を開始する。

## 徒歩経路の準備

1. 「Apps」→「Navigation」で「Walking Routes」を開く。地図で作る場合は「Draw a Route」で地図を拡大し、始点、曲がり角、終点の順にタップする。虫眼鏡で地図を移動したり、ピンから緯度・経度を直接入力したりできる。
2. GPX から作る場合は「Import GPX File」で UTF-8 のファイルを選ぶ。GPX 1.0 と [1.1](https://www.topografix.com/gpx/1/1/) の経路またはトラックを使う。4 MB、256 区間、1 区間 4,096 地点まで。単独のウェイポイントは経路に含めない。
3. 経路に名前を付けて「Save」を押す。グラスに接続して経路を選び、「Start Walk」で使用中の正確な位置情報を許可する。歩き終えたら「End Walk」で終了できる。

## Mac Link

### 初回の設定

Mac と iPhone で Tailscale を接続する。

1. iPhone で「Settings」→「Mac Link」→「Create Pairing Key」を押し、共有鍵を作成する。
2. 「Share Pairing File」で `mac-link.json` を Mac に安全に渡し、Mac 側で取り込む。取り込み後は一時コピーを削除する。

```sh
swift build --package-path ReiNeoKit --product reineo-mac
ReiNeoKit/.build/debug/reineo-mac pair /path/to/mac-link.json
```

設定の標準保存先は `~/Library/Application Support/ReiNeo/MacLink/pairing.json`（パーミッション `0600`）。`REINEO_MAC_HOME` を使う場合は、以降のコマンドも同じディレクトリで実行する。ポートは `33967` 固定。ペアリング解除は Mac 側で `reineo-mac unpair`、失効とログ削除は iPhone 側の「Reset Mac Link」で行う。

### 操作とログの取得

iPhone の「Settings」→「Mac Link」で必要な権限だけをオンにする。「Allow Mac Control」で生バイトの送信、「Share Logs」で送受信・診断ログの記録と公開を許可する。どちらか一方でもオンで Tailscale 上の待ち受けが有効になると、状態が「Relaying」になる。ログには認証情報、音声、会話本文、徒歩案内中の位置が含まれる。

```sh
# 現在末尾のカーソルだけを取得
ReiNeoKit/.build/debug/reineo-mac logs --now

# 指定経路（ble / mfi）に生バイトを送信（--stdin で生バイト入力も可）
ReiNeoKit/.build/debug/reineo-mac send ble 01020304

# カーソル以降のログを取得（--follow で追従出力）
ReiNeoKit/.build/debug/reineo-mac logs --after <GENERATION_UUID>:<SEQUENCE> --limit 100
```

| コマンド | 動作 |
| --- | --- |
| `reineo-mac pair <file\|->` | iPhone から共有した `mac-link.json` を検証して保存 |
| `reineo-mac unpair` | Mac 側のペアリング設定を削除 |
| `reineo-mac send <ble\|mfi> <HEX\|--stdin>` | 指定経路の実送信キューへ生バイトを 1 回投入（フレーム解釈・自動再送なし） |
| `reineo-mac logs --now` | 現在末尾のカーソルだけを取得 |
| `reineo-mac logs [--after CURSOR] [--limit N] [--follow]` | 記録済みログをカーソル指定で取得（省略時は保持先頭から） |

標準出力は 1 実行 1 JSON（`--follow` 時は JSON Lines）、時刻は Unix ミリ秒、バイト列は Base64 で出力する。終了コードは `0`（成功）、`2`（入力不正）、`3`（接続・認証失敗）、`4`（iPhone 側の明示拒否）、`5`（送信後の応答消失で結果不明）、`6`（カーソル失効またはリセット）。

iOS のサスペンド中に応答がない場合は ReiNeo を前面に開いてから再実行する。送信結果が `outcome_unknown`（終了コード `5`）のときは自動で再送せず、`logs` で実際の送受信記録を確認する。

### ログの管理

「Glasses」→「Storage & Logs」で iPhone に保存されているログ件数・容量と除外・退避状況を確認でき、「Delete All Logs」で全削除できる。ログは本文合計 64 MiB まで保持し、上限を超えると古い記録から自動で削除される。グラス本体の診断データは「Collect Glasses Logs」で取得し、「Share Logs」がオンの間だけ `kind` が `deviceLog` の記録として保存される。`text` はアーカイブ内のファイル名を示し、同じ `chunk` の行を `offset` 順に並べて Base64 復号すると元のファイルを復元できる。
