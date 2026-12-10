# dimhop

キーボードで操作できる macOS 用ファイルマネージャーです。タブ・分割ペイン、メディアプレビュー、テキスト編集、オンデマンドのリモート同期を使えます。名前の由来は dimension + vim + hop です。

## この Mac にインストール

macOS 14 以降に対応します。配布 ZIP を展開し、Finder で `dimhop.app` を「アプリケーション」にコピーして起動します。更新時は先に dimhop を終了してください。[最新版をダウンロード](https://github.com/uekann/dimhop/releases/latest) · [インストールと Finder の有効化](docs/src/install.md)

**ソースから作る場合**は Swift 6.1 以降の Xcode または Command Line Tools を用意して、次を実行します。

```sh
./Scripts/build-app.sh
```

最後に `dist/dimhop.app`、そのアプリが起動中なら `dist/dimhop-update.zip` のパスが表示されます。

SFTP・SMB・FTPS は同梱の rclone を使います。NFS は macOS がマウントし、その上のファイルを rclone が転送します。rsync 接続には macOS の rsync を使います。同梱 rclone が宣言する最低 OS は macOS 26 です。14・15 でのリモート同期は未検証です。[対応 OS と rclone の指定方法](docs/src/install.md)

## 使い方

| やりたいこと | ガイド |
| --- | --- |
| ファイルを開く・移す | [最初の5分](docs/src/start.md) · [操作とコマンド](docs/src/usage.md) |
| 画像・PDF・動画を表示する | [プレビューと編集](docs/src/media.md) |
| NAS やサーバーを登録する | [接続と転送](docs/src/sync.md) · [認証別 TOML 例](docs/src/authentication.md) |
| `~/.config/dimhop/config.toml` を編集する | [設定リファレンス](docs/src/configuration.md) · [キーの記法と全操作](docs/src/keybindings.md) |
| 接続エラーを調べる | [トラブルシューティング](docs/src/troubleshooting.md) |

日本語ガイドをブラウザで読むには `mdbook build docs` を実行し、`docs/book/index.html` を開きます。Mac でビルドすると、サイドバーのアイコン一覧に SF Symbols の図柄も収録されます。生成したガイドはオフラインで開けます。

## 開発と配布

| 目的 | コマンド・設定 |
| --- | --- |
| テストを実行 | `./Scripts/test.sh`。ビルド済みアプリの rclone、または PATH の rclone を使用 |
| CPU を指定してビルド | `./Scripts/build-app.sh release universal` は Apple Silicon と Intel の両方に対応。省略時はこの Mac 向け |
| Developer ID で署名 | `DIMHOP_SIGN_IDENTITY` に署名 ID を指定。本体・機能拡張・rclone に適用。省略時はローカル用の ad hoc 署名 |

### PR とリリース

開発先は `main` です。PR を出すと **macOS tests** が Universal アプリをビルドし、一時 SFTP 共有を使った Swift テスト、ガイドの生成、配布 ZIP の展開・署名・同梱物を検査します。**Documentation consistency** は Actions 上の Qwen3 が変更箇所と関連するガイド・実装を照合します。指摘があるとマージは止まり、チェックの **Summary** に該当箇所が表示されます。

1. 配布する版の `CFBundleShortVersionString` と `CFBundleVersion` を `Scripts/Info.plist` と `Scripts/FileProvider-Info.plist` で揃え、`main` に反映します。
2. GitHub で **base を `release`、compare を `main`** にした PR を作り、チェックが通ったらマージします。
3. **Release** がそのコミットを再ビルド・検証し、`v<バージョン>` の GitHub Release に Universal ZIP と `SHA256SUMS` を公開します。公開済みのタグは次の版では再利用できません。

配布前の予行には **Actions → Release → Run workflow** を使います。検証した ZIP を実行結果の **Artifacts** から取得できます。この手動実行ではタグや Release は作成されません。GitHub で生成するアプリの署名は ad hoc です。

- **同期の往復テスト**はループバックの専用サーバーを使います。`DIMHOP_TEST_<TYPE>_PORT`、`DIMHOP_TEST_<TYPE>_ROOT`、必要に応じて `DIMHOP_TEST_<TYPE>_PATH` で共有を指定します。SMB Kerberos の一覧・取得テストには `DIMHOP_TEST_SMB_KERBEROS_CACHE` と任意の `DIMHOP_TEST_SMB_SPN` も指定します。
- **iCloud の状態テスト**は `DIMHOP_TEST_CACHED_ICLOUD_DIRECTORY` に全項目を取得済みのテストフォルダを指定します。読み取り専用です。
- **サイドバーの描画テスト**は画面収録を許可したターミナルで `DIMHOP_TEST_SIDEBAR_COMPOSITING=1 ./Scripts/test.sh --filter sidebarComposites` を実行します。

rclone のバージョンと SHA-256 は `Scripts/bundle-rclone.py` で固定しています。ビルド時に取得・検証し、再ビルドでもキャッシュを検証します。更新時は公式の署名付き `SHA256SUMS` を照合します。配布物の `Contents/Resources/Licenses/rclone.txt` に MIT ライセンス、Go・依存ライブラリの表記、対応ソースへのリンクがあります。[rclone のリリース署名](https://rclone.org/release_signing/) · [ライセンス](https://rclone.org/licence/)

SwiftTerm、TOMLDecoder、同梱フォントのライセンスは `Contents/Resources/Dimhop_Dimhop.bundle/` にあります。一般配布向けの公証はビルドスクリプトとは別に行います。[Apple の公証手順](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)

[開発要件](REQUIREMENTS.md) · [実装の UML](docs/src/architecture.md)

## ライセンス

dimhop 本体は MIT ライセンスで配布します。アプリには同じ本文を `Contents/Resources/Licenses/dimhop.txt` に同梱しています。依存ライブラリやフォントにはそれぞれのライセンスが適用されます。[MIT ライセンス全文](LICENSE)
