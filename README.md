# dimhop

dimension + vim + hop。キーボードでフォルダやファイルを行き来する macOS 用ファイルマネージャーです。タブと分割ペイン、Vim 風の操作、zoxide ジャンプ、SFTP・SMB・FTPS・NFS・rsync・iCloud を使った同期に対応します。

## 起動

dimhop.app は macOS 14 以降で動作し、SFTP・SMB・FTPS 用の rclone を同梱しています。NFS と rsync は macOS のクライアントを使います。ソースからビルドする場合は Xcode または Swift 6.1 以降の Command Line Tools を用意してください。

```sh
./Scripts/build-app.sh
open dist/dimhop.app
```

Finder と他アプリの「開く」から NAS を利用する場合は、dimhop.app を「アプリケーション」に置き、接続を設定して Finder の「場所」から有効にします。[File Provider の設定](docs/src/sync.md)

設定ファイルは `~/.config/dimhop/config.toml` に作成されます。

## 配布用ビルド

`./Scripts/build-app.sh release universal` で Apple Silicon と Intel の両方に対応する `dist/dimhop.app` を作れます。引数を省略すると、ビルドした Mac の CPU 用になります。`DIMHOP_SIGN_IDENTITY` に Developer ID Application の署名 ID を指定すると、本体・File Provider 拡張・同梱の rclone にその署名を使います。既定はローカル用の ad hoc 署名です。

ビルド時に固定バージョンの公式配布物を取得し、SHA-256 を検証します。再ビルドでは `.build/rclone/` のキャッシュを再検証して使います。バージョンとハッシュは `Scripts/bundle-rclone.py` にあり、更新時は公式の署名付き `SHA256SUMS` と照合します。配布物の `Contents/Resources/Licenses/rclone.txt` に rclone の MIT ライセンス、Go と依存ライブラリの表記、対応するソースのリンクを収録します。[rclone のリリース署名](https://rclone.org/release_signing/)・[rclone のライセンス](https://rclone.org/licence/)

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

同期テストはビルド済みの dimhop.app があれば同梱の rclone を使います。アプリを組み立てずにテストする場合は実行可能な rclone を PATH に置いてください。SFTP・SMB・FTPS・NFS・rsync の往復テストは、ループバックで起動した専用サーバーのポート (`DIMHOP_TEST_<TYPE>_PORT`) と一時共有のパス (`DIMHOP_TEST_<TYPE>_ROOT`) を渡すと実行されます。エクスポートやモジュールは `DIMHOP_TEST_<TYPE>_PATH` で指定します。
全項目を取得済みの iCloud テストフォルダを `DIMHOP_TEST_CACHED_ICLOUD_DIRECTORY` に指定すると、読み取り専用でフォルダの保存状態も検証します。
サイドバーの半透明表示は `DIMHOP_TEST_SIDEBAR_COMPOSITING=1 ./Scripts/test.sh --filter sidebarComposites` で確認できます。画面収録を許可したターミナルで実行すると、テスト用ウインドウの背後を赤と青に切り替え、サイドバー・タブ・一覧の色を比較します。
テストスクリプトは、Xcode と単独の Command Line Tools のそれぞれで Swift Testing を使用します。開発時の受け入れ基準は [要件書](REQUIREMENTS.md) にあります。
