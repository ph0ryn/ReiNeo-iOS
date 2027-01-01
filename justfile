set default-list

# Mac でのテストと iOS アプリのビルドをまとめて実行する
check: test test-release build

# ReiNeoKit を Mac でテストする（Debug）
test:
    swift test --package-path ReiNeoKit

# ReiNeoKit を Mac でテストする（Release）
test-release:
    swift test -c release --package-path ReiNeoKit

# iOS アプリを Release ビルドする
build:
    xcodebuild -project ReiNeo.xcodeproj -scheme ReiNeo \
        -configuration Release -destination 'generic/platform=iOS' build

# テスト用 iPhone で画面テストを実行する（事前条件は docs/development.md を参照）
test-ui device_id team_id:
    xcodebuild -project ReiNeo.xcodeproj -scheme ReiNeo \
        -destination {{ quote("platform=iOS,id=" + device_id) }} \
        -parallel-testing-enabled NO DEVELOPMENT_TEAM={{ quote(team_id) }} test

# Mac Link 用の reineo-mac をビルドする
build-mac:
    swift build --package-path ReiNeoKit --product reineo-mac
