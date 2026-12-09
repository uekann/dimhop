# トラブルシューティング

**診断ログ**は「設定」→ **ログを開く** で表示します。対象の `<接続ID>.log` を選び、エラー直前に成功した操作を確認します。ログにはファイル名やパスが含まれます。

## 接続・認証

| 症状 | 確認すること |
| --- | --- |
| TOML を保存しても場所が増えない | 「設定」の先頭にあるエラー。`id`・`type`・`remote_path` と、iCloud 以外の `host` を確認 |
| 設定は有効だがサイドバーに出ない | `enabled` と `[[sidebar.place]]` の `source = "remotes"` を確認。保存先は接続 ID で自動管理 |
| SFTP のホスト鍵エラー | `known_hosts` のホスト名とポートを確認 |
| エージェントで失敗 | `ssh-add -l` で鍵を確認。Finder 起動時とターミナルで同じエージェントを使っているか確認 |
| OpenSSH の別名で失敗 | ターミナルで `sftp -oBatchMode=yes -oStrictHostKeyChecking=yes -oRequestTTY=no -oRemoteCommand=none office` を試す。`office` は設定の別名に置き換える |
| パスワードを求められる | 「設定」→ 接続の「パスワード」→「キーチェーンに保存」。`auto`・`password` は初回通信で保存済みの資格情報を照会 |
| SMB Kerberos で失敗 | `klist -c …` の期限と `kerberos_ccache` のパス、SMB サービスのホスト名を確認 |
| SMB で `no route to host` | NAS へのネットワーク経路を確認し、対象接続の「今すぐ同期」 |
| SMB の取得時に `broken error response format` が出る | Impacket 0.13.1 のテスト共有では、全バイトを読んだ後の終端応答で同梱 rclone が失敗します。dimhop はこの取得を失敗として扱います |
| SMB の名前変更で `stat` と `File Not Found` が出る | ログのパスが変更先か確認してください。go-smb2 のテスト共有では、新しい名前の存在確認で処理が止まり、元の名前でファイルが残りました |
| FTPS の証明書エラー | 証明書のホスト名と `host`、`ca_cert`、明示的／暗黙的 TLS の設定を確認 |
| NFS のアクセス拒否 | エクスポートのパスとサーバー側の許可、「システム設定」→「ファイルとフォルダ」のネットワークボリューム許可を確認 |
| rsync は閲覧できるが書けない | `remote_path` の先頭のモジュール名と書き込み権限を確認 |

[SFTP・SMB の認証別の設定例](authentication.md) · [TOML の全項目](configuration.md)

## ファイルや変更が反映されない

| 症状 | 操作 |
| --- | --- |
| 一覧にあるファイルを開けない | 同じフォルダで `⌘R`。直下の一覧と、変更された取得済みファイルを照合 |
| サイズと更新日時が同じなのに中身が古い | 手元が未編集なら右クリック →「ローカルのコピーを削除」→ もう一度開く |
| `dial tcp … i/o timeout` | Mac からホスト・ポートに接続できなかった。ネットワークや VPN を確認し、対象接続の「今すぐ同期」で再試行 |
| アップロードが始まらない | オフライン・低電力・一時停止の表示を確認。対象項目を右クリック →「今すぐアップロード」 |
| 新しいフォルダをまだ送信できない | ファイルをそのままペーストできる。通信回復後、親から順に送信 |
| Mac の空き容量を増やしたい | 「ローカルのコピーを削除」。リモートの名前と中身を保持 |
| 競合が出た | 「設定」の競合件数と `~/Library/Application Support/dimhop/Conflicts` のサーバー版を確認 |

| ログの表示 | 意味 |
| --- | --- |
| `operations/list · start · directory` | 指定フォルダ直下の一覧を取得。`/` は接続のルート |
| `operations/list · start · tree` | フォルダのダウンロードなどで、対象の子孫も取得 |
| `operations/stat` | 1項目の種類・サイズ・更新日時を照会 |
| `operations/copyfile` | ファイル転送 |
| `upload · skipped` | 送信を見送り。`source no longer exists` は移動・削除済み、`symbolic link` はリンク |
| `mkdir`・`stat` → `i/o timeout` | 新規フォルダをサーバー上で確認できなかった |

## Finder に出ない・一覧が空になる

1. 「アプリケーション」に入れた dimhop を開きます。
2. 「設定」→「同期」で対象の **Finder への登録** を確認します。「Finder で開く」を押し、有効化の表示が出たら選びます。[拡張の設定](install.md)
3. 以下を手掛かりに対象のログを見ます。

| ログ | 意味・対処 |
| --- | --- |
| `file-provider · XPC attached` | 拡張が本体に接続済み |
| `list · root · 7 items` | Finder へルート直下の7件を返した |
| `list · working-set` | macOS がルートと閲覧済みフォルダの一覧を確認中 |
| `retired identifiers` | 接続先変更後に古い項目の識別子を更新 |
| `XPC reconnect`・`registration` エラーが続く | 古いビルドを終了し、インストール先の本体を起動 |
| 「起動中に dimhop が更新されました」 | `⌘Q` で終了し、更新先の dimhop を開く。本体と同じビルドの Finder 拡張が接続する |
| `operations/list` が失敗 | 上の「接続・認証」を確認 |

**Finder のサイドバーから外した**場合は、Finder の「設定」→「サイドバー」→「場所」で「クラウドストレージ」をオンにします。「よく使う項目」に戻すには `⇧⌘G` で `~/Library/CloudStorage` を開き、⌘ を押しながら対象フォルダをドラッグします。[Apple の Finder サイドバーガイド](https://support.apple.com/ja-jp/127254)

## キーが効かない・開くアプリを変えたい

一覧をクリックして `?` で現在の割り当てを確認します。連続キーは先頭のキーを単独操作に割り当てるとそちらが先に実行されます。検索欄とエディタでは入力先がキーを受け取ります。[キーの書き方](keybindings.md)

開くアプリは `i` で種類ごとの既定を、`o` で今回のアプリを選べます。[プレビューと編集](media.md)
