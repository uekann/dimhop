# この Mac にインストールする

**macOS 14 以降**の Mac で使えます。ビルド済みの `dimhop.app` には rclone と Finder 用の機能拡張が入っています。

## ビルド済みのアプリを使う

1. 起動中の dimhop を `⌘Q` で終了します。
2. Finder でビルド時に表示されたファイルを選びます。`dimhop-update.zip` の場合は空のフォルダに移して展開します。**dimhop.app** を `⌘C` でコピーします。
3. `⇧⌘A` で「アプリケーション」を開き、`⌘V` で貼り付けます。
4. **「アプリケーション」の dimhop** をダブルクリックします。

更新も同じ手順です。Finder が尋ねたら「置き換える」を選びます。個人設定は `~/.config/dimhop/config.toml` に保存されます。

## ソースからビルドする

Swift 6.1 以上の Xcode または Command Line Tools が必要です。初回ビルドで依存ライブラリと rclone を取得します。

```sh
./Scripts/build-app.sh
```

最後に表示されたパスが今回のビルドです。Finder で選択するコマンドは次の通りです。

| ビルド時の状態 | コマンド |
| --- | --- |
| 通常 | `open -R dist/dimhop.app` |
| `dist/dimhop.app` が起動中 | `open -R dist/dimhop-update.zip` |

この Mac 向けのビルドにはローカル用の署名が付きます。Apple Silicon と Intel の両方に配布するビルドは `./Scripts/build-app.sh release universal` です。

## Finder からも NAS を開く

1. dimhop に接続先を追加します。[SFTP・SMB の設定例](authentication.md)
2. dimhop の「設定」→「同期」で、接続名の横にある **Finder で開く** をクリックします。
3. Finder に **有効にする** が表示されたら選びます。

拡張が無効のときは、macOS の「システム設定」で「ファイルプロバイダ」を検索し、dimhop をオンにします。最近の macOS では「一般」→「ログイン項目と機能拡張」から開けます。[Apple の機能拡張設定](https://support.apple.com/ja-jp/guide/mac-help/mtusr003/mac)

| 使いたい機能 | 用意するもの |
| --- | --- |
| ローカル・iCloud Drive の閲覧、画像・動画のプレビュー | dimhop.app |
| SFTP・SMB・FTPS | dimhop.app と接続先の設定 |
| NFS・rsync | macOS 付属のクライアントと接続先の設定 |
| `z` でよく使うフォルダへジャンプ | zoxide |
