# 接続と転送

iCloud Drive はサイドバーから開けます。NAS やサーバーを追加するには「設定」→ **TOML を開く** で `[[remote]]` を書き、保存します。[SFTP・SMB の認証別の設定例](authentication.md)

## 接続方式を選ぶ

| `type` | `remote_path` の例 | 用意するもの |
| --- | --- | --- |
| `sftp` | `/srv/projects`、`projects` | SSH サーバー、ホスト鍵、ログイン名または OpenSSH の別名 |
| `smb` | `Shared/Projects` | 共有名、パスワード・ゲスト・Kerberos のいずれか |
| `ftps` | `/files` | FTP over TLS のホスト、ユーザー、パスワード |
| `nfs` | `/exports/work` | Mac からアクセスできる NFS エクスポート |
| `rsync` | `archive/photos` | rsync デーモンのモジュール名 |
| `icloud` | `Projects` | Mac で有効な iCloud Drive。`host` は省略 |

`id` は接続を識別する名前です。`name` はサイドバーの表示名、`enabled = false` は接続の一時無効化です。

```toml
[[remote]]
id = "archive"
name = "資料庫"
type = "ftps"
host = "ftp.example.net"
user = "alice"
remote_path = "/files"
tls_mode = "explicit"
# ca_cert = "~/certs/company-ca.pem"
```

FTPS の暗黙的 TLS は `tls_mode = "implicit"`。NFS は macOS がマウントし、rsync は `host::モジュール` 形式で接続します。rsync の移動・名前変更では、コピー先の照合が済むまで元ファイルの容量も必要です。[設定値一覧](configuration.md) · [rsync の接続形式](https://download.samba.org/pub/rsync/rsync.1)

### NFS・rsync・iCloud の設定例

使う接続のブロックだけをコピーします。通常の iCloud Drive はサイドバーから直接開けます。

```toml
[[remote]]
id = "exports"
type = "nfs"
host = "storage.example.net"
remote_path = "/exports/work"

[[remote]]
id = "backup"
type = "rsync"
host = "backup.example.net"
remote_path = "archive/photos"

[[remote]]
id = "icloud-work"
type = "icloud"
remote_path = "Projects"
keep_days = 7
```

## 取得・更新する

| したいこと | 操作・動作 |
| --- | --- |
| フォルダを見る | 初回は一覧を取得。以後10分は再利用し、期限後も前の一覧を表示しながら更新 |
| 今すぐ再読込 | `⌘R`。表示中の直下の一覧と、取得済みで版が変わったファイルを更新 |
| 中身だけ取得 | `D`。フォルダは配下も取得 |
| ファイルを開く | `l`。未取得なら開く前に取得。別の場所へペーストする場合も自動取得 |
| 取得済みの画像・PDF・動画を見る | 手元の内容をすぐ表示。裏で版を調べ、変更があれば表示中に差し替え |
| 編集する・外部アプリで開く | オンラインでは手元とサーバーの版を照合してから開く |
| 保存容量を空ける | 右クリック → **ローカルのコピーを削除**。取得記録で安全を確認し、名前とフォルダ構造を保持 |
| 保持期間を変える | `keep_days`、`keep_minutes`、フォルダ別の `[[remote.retention]]`。[設定例](configuration.md#保存期間--remoteretention) |

照合にはサイズと更新日時を使います。オフラインでは保存済みの版を開けます。名前の一覧とファイル本体は別に保存します。

## アップロードする

| 状況 | 動作 |
| --- | --- |
| 同期フォルダにファイルを追加 | オンラインかつ低電力モードがオフなら送信開始。Finder からの追加も対象 |
| 新規フォルダの送信前にペースト | Mac に保存し、親フォルダ、子ファイルの順に送信 |
| ネットワークが切れた | 保留し、再接続時や定期同期で再試行 |
| 特定の項目を今すぐ送る | 右クリック → **今すぐアップロード** |
| 接続ごとに開始／停止 | 「設定」→「同期」→ **今すぐ同期**／**同期を停止**。同時に最大3接続 |
| すべての接続を開始 | **すべて今すぐ同期**。停止した接続の自動同期も手動の再開まで休止 |

進捗はウインドウ右下に表示します。新しい転送が加わると約1秒間、一覧が開きます。あとからすべての転送を見るには進捗にポインタを合わせます。まとめて要求したダウンロードは1本にまとまり、**×** でその要求を止められます。

ダウンロードはアップロードに優先します。取得順は、プレビュー中のファイル、通常のダウンロード、閉じた動画の残りです。[動画の再生と先読み](media.md)

## 保存状態の読み方

| 一覧の印 | 状態 |
| --- | --- |
| Mac | ローカルのみに存在 |
| 雲と下矢印 | リモートのみに存在。フォルダでは配下に未取得の項目あり |
| チェック付きの雲 | 取得済み。フォルダは配下も取得済み |
| 上向き／下向きの丸い矢印 | アップロード／ダウンロード待ち・転送中 |
| 循環する矢印付きの雲 | 取得済みの項目にサーバー側の更新あり |
| 鉛筆 | サーバー側と手元の両方に変更あり |
| 雲 | フォルダ配下の保存状態を確認中 |

iCloud Drive を直接使う場合、転送と保存容量は macOS が管理します。dimhop は隠し項目も含めて子孫の状態を調べます。`.DS_Store` と dimhop の一時ファイルは集計から除きます。

## Finder と他アプリから開く

最初に、dimhop の「設定」→「同期」→ **Finder で開く** を押します。「有効にする」が出たら選びます。[インストールと拡張の有効化](install.md)

| 場所・操作 | 結果 |
| --- | --- |
| Finder の「場所」、他アプリの「開く」「保存」 | 各接続が表示される。実際のパスは macOS が `~/Library/CloudStorage` の下に割り当てる |
| ファイルを開く | その版の中身を取得。Finder と dimhop の同時要求も1回にまとめる |
| ダウンロードを削除する | 両方に未取得状態を反映。使用中や未送信の編集は保護 |
| 項目を作成・編集・移動・削除する | 同じ接続を通してサーバーにも反映 |
| dimhop のパスバーで親をクリック | 接続名からその階層へ戻る |
| 別のクラウドプロバイダを見る | その場所は元のプロバイダが管理 |

dimhop の作業用コピーは `~/Library/Application Support/dimhop/Mirrors/<id>` にあります。Finder 用の拡張は必要に応じて本体を起動します。[Apple の File Provider 解説](https://developer.apple.com/videos/play/wwdc2021/10182/)

## 削除・競合・ログ

| 操作・状態 | 結果・保存先 |
| --- | --- |
| `⌘Delete` を確定 | リモートでは完全削除。通常のローカル項目はゴミ箱へ |
| サーバーと手元の両方で変更 | 手元の編集を保持。サーバー版を `~/Library/Application Support/dimhop/Conflicts` に保存 |
| 接続設定を削除 | 専用ミラーをゴミ箱へ。接続プロセス、一覧、取得記録、サムネイルを片付ける。サーバーの実ファイル、ログ、競合コピーは保持 |
| ログを見る | 「設定」→ **ログを開く**。新しいタブで `Logs/<接続ID>.log` を選ぶ |

ログには対象パス、結果、rclone のジョブ ID、動画の取得範囲が記録されます。512 KiB を超えると古い行から整理します。[エラー別の対処](troubleshooting.md) · [通信の構成と UML](architecture.md)
