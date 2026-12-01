# dimhop

dimension + vim + hop。キーボードでフォルダやファイルを行き来する macOS 用ファイルマネージャーです。タブと分割ペイン、Vim 風の操作、zoxide ジャンプ、SFTP・SMB・iCloud を使った同期に対応します。

## 起動

macOS 14 以降と、Xcode または Swift 6.1 以降の Command Line Tools が必要です。

```sh
./Scripts/build-app.sh
open dist/dimhop.app
```

Finder と他アプリの「開く」から NAS を利用する場合は、dimhop.app を「アプリケーション」に置き、接続を設定して Finder の「場所」から有効にします。[File Provider の設定](docs/src/sync.md)

設定ファイルは `~/.config/dimhop/config.toml` に作成されます。

## ドキュメント

[最初の5分](docs/src/start.md) · [目的別ガイド](docs/src/index.md) · [設定](docs/src/configuration.md) · [操作一覧](docs/src/keybindings.md)

```sh
mdbook build docs
open docs/book/index.html
```

## テスト

```sh
./Scripts/test.sh
```

同期テストには `rclone` が必要です。SFTP・SMB の往復テストは、テスト用の接続先を環境変数で渡すと実行されます。
全項目を取得済みの iCloud テストフォルダを `DIMHOP_TEST_CACHED_ICLOUD_DIRECTORY` に指定すると、読み取り専用でフォルダの保存状態も検証します。
テストスクリプトは、Xcode と単独の Command Line Tools のそれぞれで Swift Testing を使用します。開発時の受け入れ基準は [要件書](REQUIREMENTS.md) にあります。
