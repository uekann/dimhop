# dimhop

dimension + vim + hop。キーボードでフォルダやファイルを行き来する macOS 用ファイルマネージャーです。タブと分割ペイン、Vim 風の操作、zoxide ジャンプ、SFTP・SMB・iCloud を使った同期に対応します。

## 起動

macOS 14 以降と Xcode が必要です。

```sh
./Scripts/build-app.sh
open dist/dimhop.app
```

設定ファイルは `~/.config/dimhop/config.toml` に作成されます。

## ドキュメント

[日本語ガイド](docs/src/index.md) · [設定](docs/src/configuration.md) · [操作一覧](docs/src/keybindings.md)

```sh
mdbook build docs
open docs/book/index.html
```

## テスト

```sh
swift test
```

同期テストには `rclone` が必要です。SFTP・SMB の往復テストは、テスト用の接続先を環境変数で渡すと実行されます。
