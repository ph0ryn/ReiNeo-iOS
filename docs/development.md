# ReiNeo の開発手順

## ビルドと署名

iOS 26 以降の iPhone に対応する。開発環境の例は Xcode 27.3 と Swift 6.4。`ReiNeoKit` は Swift Package Manager のローカルパッケージで、Mac のコマンドラインツールとテストには macOS 26 以降を使う。

1. `ReiNeo.xcodeproj` を Xcode で開く。スキームは `ReiNeo` を選ぶ。
2. 実機に入れるときは、Xcode に登録した Personal Team の ID を `Config/Local.xcconfig` に設定する。必要に応じて一意の Bundle ID を同じファイルで指定する。既存の登録を使う端末では Bundle ID と署名チームを維持する。変更すると以前のアプリの Keychain 項目を読めなくなる場合がある。
3. 海外版の音声サービスや現在地の気温を使う場合は、ビルド前にアプリ共通の設定を `ReiNeo/cloud-client.json` に置く。`account`、`api`、`voice` の各項目に `appId` と `appKey` を指定する。Xcode がアプリに同梱するため、アプリ本体から読み取れる。ユーザーのメールアドレス、パスワード、トークンは含めない。同梱しなくてもグラスの登録とオフラインの操作はできる。
4. iPhone でデベロッパモードを有効にして接続し、実行先に選んで Run する。通常の操作に Mac は必要ない。開発用の署名が期限を迎えたら同じ設定で再ビルドする。

`Config/Local.xcconfig` の記入例は次のとおり。このファイルと `ReiNeo/cloud-client.json` は Git の管理対象に含めない。

```xcconfig
DEVELOPMENT_TEAM = YOUR_TEAM_ID
```

## 自動テスト

Mac でリポジトリのルートから [`ReiNeoKit` のテスト](verification.md#自動テスト)とアプリのリリースビルドを実行する。

```sh
swift test --package-path ReiNeoKit
swift test -c release --package-path ReiNeoKit
xcodebuild -project ReiNeo.xcodeproj -scheme ReiNeo \
  -configuration Release -destination 'generic/platform=iOS' build
```

画面テストには、グラスの登録も ReiNeo の履歴もないテスト用の iPhone を使う。`DEVICE_ID` は Xcode に表示される端末の識別子、`YOUR_TEAM_ID` は[署名に使うチームの ID](#ビルドと署名) に置き換える。

```sh
xcodebuild -project ReiNeo.xcodeproj -scheme ReiNeo \
  -destination 'platform=iOS,id=DEVICE_ID' \
  -parallel-testing-enabled NO DEVELOPMENT_TEAM=YOUR_TEAM_ID test
```

## iPhone の初期設定

1. 「Glasses」→「Find Nearby Glasses」でグラスを選ぶ。iOS のペアリングが求められたら表示された機器を確認する。登録済みの場合はグラスを開いて「Connection Details」で接続を確認する。
2. 「Settings」→「RayNeo Account」を開く。クライアント設定が同梱されていない旨の表示がある場合は、[ビルドと署名](#ビルドと署名)の手順で設定を追加してビルドし直す。
3. メールアドレスとパスワードでログインし、「Voice Language」で認識言語を選ぶ。グラスのマイクをオンにして、使いたい機能を開始する。Life Log を使う場合は「Apps」→「Life Log」で「Life Log on Glasses」をオンにする。iPhone に保存する録音はログインせずに使える。
4. 設定変更後はグラスからの読み戻しを待つ。確認できない場合は「Refresh」で状態を取得し直し、意図した値か確認する。

### ロック中の BLE 自動復元を確認する

1. 「Connection Details」で BLE が「Verified」、iOS のアクセサリ管理に追加済みであることを確かめる。録音、案内、通信や保存の処理が終わってから iPhone をロックする。再起動直後なら先に一度ロックを解除する。
2. `xcrun devicectl device info processes --device DEVICE` で `ReiNeo.app/ReiNeo` のプロセス番号を記録する。`DEVICE` は `xcrun devicectl list devices` の対象機器で置き換える。
3. 試験中の ReiNeo だけを `xcrun devicectl device process terminate --device DEVICE --pid PID --kill --wait` で終了し、前の番号のプロセスが消えたことを確認する。`PID` には直前に確認した番号を使う。
4. ReiNeo を起動する操作はせずに Bluetooth の通知を待つ。手順 2 で新しい番号を確認してから ReiNeo を開き、「Connection Details」→「Connection Activity」で `Bluetooth restored` と `Glasses authenticated` を確認する。画面を開く前にプロセスを確認できなければ自動起動の成否は判定できない。

[iOS の再起動条件](https://developer.apple.com/documentation/technotes/tn3115-bluetooth-state-restoration-app-relaunch-rules)には待機中の Bluetooth 操作と対応するイベントが含まれる。強制終了の方法、Bluetooth 設定の変更、再起動後のロック解除の有無で条件が変わる。

## 予定を共有する

「Settings」→「Schedule」→「Choose Events」を開く。iOS ではイベントの読み取りに[カレンダーのフルアクセス](https://developer.apple.com/documentation/eventkit/accessing-the-event-store)が必要。送信対象を選び、「Include Titles」と「Include Locations」で内容を選ぶ。「Review」で置き換える予定の件数を確認する。「Share」または「Replace」を押すと、グラスの予定一覧を再照会して送る。ダッシュボードへ表示するには「Glasses」→「Dashboard」で「Schedule」を追加する。

## Muse の接続

1. 登録済みの対応機を接続し、「Apps」→「Muse」で「iPhone Relay」と、グラスが報告する「SDK Token」「Muse App」の状態を確認する。
2. トークンが未設定なら「Enter SDK Token」から本人の [Muse SDK トークン](https://gadgets.muse.ai/settings/sdk-tokens)を入力して保存する。既存のトークンはそのまま使える。「Forward Logs」がオンの場合、入力したトークンも通信ログに残り、Mac に転送される。
3. 未ペアリングなら「Start Pairing」を押す。Muse アプリの「Settings」→「Devices」で該当する「MuseGadget」を追加する。ネットワーク選択では「RayNeo Phone Network」を選ぶ。ReiNeo に戻り「Paired」を確認する。解除は Muse アプリで行う。
4. 音声入力も使う場合は、RayNeo へのサインインと「Voice Language」を確認し、グラスから入力を開始する。

## 徒歩経路の準備

1. 「Apps」→「Navigation」で「Walking Routes」を開く。地図で作る場合は「Draw a Route」で地図を拡大し、始点、曲がり角、終点の順にタップする。虫眼鏡で地図を移動したり、ピンから緯度・経度を直接入力したりできる。
2. GPX から作る場合は「Import GPX File」で UTF-8 のファイルを選ぶ。GPX 1.0 と [1.1](https://www.topografix.com/gpx/1/1/) の経路またはトラックを使う。4 MB、256 区間、1 区間 4,096 地点まで。単独のウェイポイントは経路に含めない。
3. 経路に名前を付けて「Save」を押す。グラスに接続して経路を選び、「Start Walk」で使用中の正確な位置情報を許可する。歩き終えたら「End Walk」で終了できる。

## Mac Link

### 初回の設定

Mac と iPhone で Tailscale を接続する。Mac の Tailscale IPv4 アドレスを確認し、ターミナルで次のコマンドを実行する。例の IP は実際の値に置き換える。

```sh
swift build --package-path ReiNeoKit --product reineo-mac
ReiNeoKit/.build/debug/reineo-mac setup 100.80.10.20 33967
```

`setup` は既存のファイルを上書きしない。標準の保存先は `~/Library/Application Support/ReiNeo/MacLink/`。`REINEO_MAC_HOME` を使う場合は、以降のコマンドも同じディレクトリで実行する。

事前共有鍵を含む `mac-link.json` を自分の iPhone に安全に渡し、「Settings」→「Mac Link」→「Import Mac Configuration」で読み込む。読み込み後は転送用のコピーを取り除き、Mac 上の原本を保管する。ポートの既定値は 33967。

### 接続と操作

```sh
ReiNeoKit/.build/debug/reineo-mac serve
```

Mac は設定した Tailscale アドレスで待ち受ける。iPhone で送信先を確かめ、必要な権限だけを有効にする。「Allow Mac Control」で通信の操作、「Forward Logs」で送受信記録の転送を許可する。ログには認証情報、音声、会話本文、徒歩案内中の位置が含まれる。開発時に内容を表示するには `serve --live` を使う。

| 待ち受け中の入力 | 動作 |
| --- | --- |
| `state` | iPhone の権限とグラスの接続状態を表示 |
| `status` | BLE で現在の状態を照会 |
| `frame BLE 14 0801100c1a0c7b22616374696f6e223a317d` | バス 14 に録音一覧の読み取り要求を送信。ヘッダー、連番、CRC は Mac が付ける |
| `ble HEX`、`mfi HEX` | 指定経路に 16 進数のバイト列をそのまま送信。フレームを含めた入力が必要 |
| `quit` | 待ち受けを終了 |

開発終了時は iPhone の両権限をオフにする。iOS のサスペンド中に応答がない場合は、グラスを操作するか ReiNeo を開き、`state` で再接続を確認する。設定変更の成否が不明なときは先に読み取りで確認する。

### ログの確認

「Glasses」→「Storage & Logs」で iPhone の未送信件数と送信済み件数を確認する。グラス本体の診断データは「Collect Glasses Logs」で取得する。ログ転送がオフの間は診断ファイルの検査だけを行う。Mac の受信記録は `received.sqlite` に保存される。

フレームの件数や受領確認を調べるには `frames` を使う。通信本文、音声、診断メッセージは出力しない。引数に 0〜255 のバス番号を指定すると、そのバスだけを表示する。

```sh
ReiNeoKit/.build/debug/reineo-mac frames
ReiNeoKit/.build/debug/reineo-mac frames 15
```

同じ `frame` の断片を受信順にまとめ、フレームごとに JSON を 1 行出力する。`time` と `endTime` は iPhone で最初と最後の断片を記録した時刻（Unix エポックからのミリ秒）、`size` はヘッダーを含むバイト数。`connection`、`bus`、`sequence` で送信と受領確認を照合し、`link` で BLE と MFi を区別できる。`needsAck` は確認の要求、`acknowledgment` は確認応答を表す。

| `result` | 意味 |
| --- | --- |
| `verified` | 長さ、CRC、バス、番号、応答種別が一致した。共通メッセージでは `messageType` も出力する |
| `omitted` | 予定や通知の本文など、通信記録に含めない範囲がある |
| `incomplete` | 記録の末尾などでフレーム全体がまだ届いていない |
| `invalid` | 断片を結合した結果がフレームの形式や記録情報と一致しない |

元の断片、診断記録、フレームを特定できなかった範囲も確認するには `export` を使う。

```sh
umask 077
ReiNeoKit/.build/debug/reineo-mac export > "$HOME/reineo-trace.jsonl"
```

出力は 1 行 1 件の JSON。時刻は Unix エポックからのミリ秒、バイト列は Base64 で表す。`chunk`、`offset`、`size` でコールバック内の範囲を、`frame` で複数回に分かれたフレームを照合する。除外された範囲は理由とサイズから判別する。出力先には機密データを保管できる場所を選ぶ。

グラスから取得したログは `kind` が `deviceLog` の行に入る。`text` はアーカイブ内のファイル名を示す。テキストログや RNEvents の辞書・イベントファイルを復元するには、同じ `chunk` の行を `offset` 順に並べ、Base64 を復号した `bytes` を連結する。
