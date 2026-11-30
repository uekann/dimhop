# はじめに

dimhop は、キーボードでファイルやフォルダを行き来できる macOS 用のファイルマネージャーです。名前は dimension、vim、hop に由来します。macOS 14 以降で使えます。

Xcode を用意し、リポジトリのルートでビルドして起動します。

```sh
./Scripts/build-app.sh
open dist/dimhop.app
```

`open -a ./dist/dimhop.app ~/Projects` のように、フォルダを指定して起動することもできます。zoxide ジャンプには `zoxide`、SFTP・SMB や iCloud ミラーには `rclone` が必要です。ファイルの閲覧や通常のローカル操作は、この2つを入れずに使えます。

初回起動時に `~/.config/dimhop/config.toml` を作成します。アプリメニューの「TOML 設定を開く」から編集できます。旧版から移行する場合は、新しい保存先が空のときに設定と同期の記録を引き継ぎます。
