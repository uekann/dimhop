# TOML 設定リファレンス

「dimhop」→ **TOML 設定を開く** で `~/.config/dimhop/config.toml` を編集します。保存すると約2秒で反映されます。すぐに反映するには「再読み込み」か `:reload`。エラーは設定画面に表示され、前回読み込めた設定が有効です。

![設定画面の「TOML を開く」と「再読み込み」](images/settings-toml.png)

| 書き方 | 意味 |
| --- | --- |
| `[preview]` | 次の見出しまでプレビューの設定 |
| `[[remote]]`、`[[sidebar.place]]` | 接続先や場所を1件追加。複数記述可 |
| `"tab"`、`true`、`13` | 文字列には引用符を付ける。真偽値・数値はそのまま |
| `#` | 行末までコメント |

初回に配布時の設定ファイルをコピーします。以降は自分のファイルが設定の全体です。例えばキーの行をすべてコメントにすると、一覧のキーバインドもすべて外れます。[配布時のファイル全文](defaults.md)

## アプリアイコン

最初の見出しより上に `app_icon = "sage-white"` と書きます。色は `amber`・`sage`・`blue-gray`・`rose`、背景は `-black`・`-white`。配布時は `amber-black` です。「設定」でも選べ、Dock と「dimhop について」に反映します。Finder のアプリ本体はバンドルのアイコンを表示します。

## 起動と実行ファイル · [general]

| キー | 指定値・用途 |
| --- | --- |
| `start_directory` | 新規ウインドウの開始位置。配布時は `"~"` |
| `show_hidden` | 隠し項目の初期表示。配布時は `false`。使用中は `⇧⌘.` |
| `zoxide_path` | zoxide の実行ファイル。省略時は PATH と標準的な場所を検索 |
| `zoxide_data_dir` | zoxide のデータフォルダ。省略時は zoxide の環境設定に従う |
| `rclone_path` | 別の rclone の実行ファイル。省略時はアプリ同梱版 |
| `icloud_path` | iCloud Drive の場所。通常は `~/Library/Mobile Documents/com~apple~CloudDocs`。File Provider の共有ルートとの重複は設定エラー |

## タブとウインドウ · [tabs]

| キー | 対象 | 選べる値 |
| --- | --- | --- |
| `new_tab_layout` | `⌘T` | `"single"`（配布時）、`"right"`（左右）、`"down"`（上下） |
| `new_window_layout` | `⌘N` | 同じ3種類 |

## 一覧の表示 · [appearance]

| キー | 選べる値・省略時の挙動 |
| --- | --- |
| `scheme` | `"system"`（配布時）、`"light"`、`"dark"` |
| `default_view` | `"list"`（配布時）、`"columns"` |
| `file_icons` | `true` で種類アイコンやメディアのサムネイルを表示。配布時はオン、省略するとオフ |
| `alternating_rows` | `true` で行背景を交互に着色。配布時はオン、省略するとオフ |
| `font_name` / `font_size` | インストール済みフォント名／9〜30 pt。省略時はシステム標準 |
| `list_text_color` / `list_background_color` | 文字色／背景色。例 `"#F7F7F7"`。省略時はシステム色 |

## サイドバー · [sidebar] と [[sidebar.place]]

新しいウインドウでは、サイドバーは通常 190 pt の幅で開きます。長い項目名があるときは初期幅が広がります。境界をドラッグして幅を調整できます。ウインドウを広げると、増えた幅はファイル一覧に使われます。

```toml
[sidebar]
visible = true
translucent = true
groups = ["作業", "接続"]

[[sidebar.place]]
name = "プロジェクト"
path = "~/Projects"
group = "作業"
icon = "hammer"
key = "gp"

[[sidebar.place]]
source = "remotes"
group = "接続"
```

| キー | 意味 |
| --- | --- |
| `visible` | 起動時にサイドバーを表示する。配布時はオン、省略するとオフ |
| `translucent` | 左上のウインドウボタンからサイドバーの下端まで背景を半透明にする。配布時はオン。省略時と macOS の「透明度を下げる」が有効なときは不透明 |
| `groups` / `group` | グループの順／項目の所属。未指定のグループは末尾に追加。`group` の省略時は「よく使う項目」 |
| `name` / `path` | 固定フォルダには両方が必須。`path` は絶対パス、`~`、`~/…` のいずれか。グループ内は記述順 |
| `source` | 自動で加える場所。`"icloud"`、`"remotes"`（有効な接続先）、`"volumes"`（マウントされたボリューム）、`"trash"`（ゴミ箱） |
| `icon` | SF Symbols の名前。固定フォルダでは省略すると `folder`。[図柄を一覧から選んで設定行をコピー](sidebar-icons.md) |
| `key` | 固定フォルダ、iCloud、ゴミ箱へ移るキー。省略可 |

各項目には `path` と `source` のどちらかを指定します。`source = "remotes"` と `"volumes"` では接続先・ボリュームの名前を使うため、`name` と `key` は指定できません。

## ジャンプ · [jumps]

サイドバーに載せずにキーからフォルダへ移れます。パスは絶対パスか `~`、`~/…`。サイドバーの `key` との重複はエラーです。

```toml
[jumps]
gw = "~/Work"
"Cmd+Shift+P" = "~/Projects"
```

## キーバインド

| テーブル | 対象 |
| --- | --- |
| `[keybindings]` | ファイル一覧・メニュー |
| `[visual_keybindings]` | ビジュアル選択。未指定のキーは一覧の割り当てを使う |
| `[preview_keybindings]` | 画像・PDF・動画のプレビュー |
| `[picker_keybindings]` | アプリ・ペインの選択画面 |

左に操作名、右にキーを書きます。例は `upload_now = ["Cmd+Ctrl+U"]`。[キーの書き方と全操作](keybindings.md)

## プレビュー · [preview]

| キー | 配布時 | 選べる値 |
| --- | --- | --- |
| `open_in` | `"tab"` | `"tab"` は専用タブ。`"split"` は幅のある単一ペインの右に画像・単一 PDF・エディタを開く |
| `quick_mode` | `"gallery"` | `"gallery"` は選択に追従するペイン。`"panel"` は独立した Quick Look。省略時はパネル |
| `image_layout` / `pdf_layout` | `"paged"` | `"paged"` は1枚ずつ、`"continuous"` は縦に連続 |

## テキスト編集 · [editor]

```toml
[editor]
command = "nano"
args = ["-l"]
font_size = 15
```

| キー | 指定値 |
| --- | --- |
| `command` | `"builtin"`（配布時）、`"vim"`、`"nvim"`、`"nano"` など。PATH 上の名前か絶対パス |
| `args` | 引数の配列。ファイルパスは最後に自動追加。省略時は空。シェル展開は行わない |
| `font_name` | インストール済みフォント名。省略時は標準エディタでシステム等幅、端末で Nerd Font を優先。Powerline と日本語の補完あり |
| `font_size` | 9〜30 pt。配布時は13 |

## 定期同期 · [sync]

`interval_seconds` に1〜3600秒の整数を指定します。配布時は30。省略すると定期タイマーが止まります。ファイルを置いた直後のアップロードはファイル変更通知でも始まります。

`cache_target_gb` は有効な接続の同期フォルダに残すファイル本体の合計目標です。1 GB は10億バイトで、1バイト以上なら小数も指定できます。配布設定は20です。容量による整理を停止するには、この行を省略します。

```toml
[sync]
interval_seconds = 30
cache_target_gb = 20
```

目標を超えると、同期済みで最近使っていないファイルからローカルの内容を解放します。使用後1時間と「この Mac に保持」した項目は保護します。接続別・フォルダ別の `keep_minutes` は取得完了から独立して判定します。[大きいファイルの扱い](sync.md#キャッシュ容量)

## 接続先 · [[remote]]

1件ごとに `[[remote]]` を追加します。パスワードは「設定」→「同期」で保存します。[コピーして使える認証別の例](authentication.md) · [FTPS・NFS・rsync・iCloud の例](sync.md)

| 共通キー | 必須・指定値 |
| --- | --- |
| `id` | 必須。英数字で始まる1〜64文字。残りは英数字・ハイフン・アンダースコア。大小を区別せず一意 |
| `type` | 必須。`"sftp"`、`"smb"`、`"ftps"`、`"nfs"`、`"rsync"`、`"icloud"` |
| `remote_path` | 必須。SFTP・FTPS はサーバー上のパス、SMB は共有名から、rsync はモジュール名から。NFS はエクスポートの絶対パス、iCloud は Drive 内の相対パス |
| `name` / `enabled` | 表示名／接続の有効・無効。省略時は ID／`true` |
| `host` | iCloud 以外で必須。ホスト名・IP アドレス。OpenSSH は Host 別名も可 |
| `user` | 組み込み SFTP と FTPS で必須。OpenSSH は SSH 設定、SMB・rsync は認証方法に従う |
| `port` | 1〜65535。通常 SFTP 22、SMB 445、FTPS 21（暗黙的 TLS は990）、rsync 873。NFS は macOS が選択 |
| `auth` | SFTP は `auto/key/agent/password/openssh`、SMB は `auto/password/guest/kerberos`、FTPS・rsync は `auto/password`。省略時は `auto`、`ssh_config` 指定時は `openssh` |

| 方式 | 専用キー | 目的 |
| --- | --- | --- |
| SFTP | `key_file` | `auth = "key"` で必須。パスフレーズ付き鍵はエージェントでも利用可 |
| SFTP | `known_hosts` | ホスト鍵の照合。組み込みは通常 `~/.ssh/known_hosts`、OpenSSH は自身の設定に従う |
| SFTP | `ssh_config` | OpenSSH に渡すファイル。省略時は通常の SSH 設定 |
| SMB | `domain` / `workstation` | NTLM のドメイン（通常 `WORKGROUP`）／端末名 |
| SMB | `kerberos_ccache` / `spn` | チケットキャッシュ／サービス名。例は `~/.config/dimhop/krb5cc-work` ／ `cifs/files.example.net` |
| FTPS | `tls_mode` / `ca_cert` | `"explicit"`（既定）か `"implicit"` ／プライベート CA の PEM ファイル |
| NFS | `nfs_version` / `mount_port` | `3` か `4`（省略時は自動）／NFSv3 の mountd の固定ポート |

## 保存期間 · [[remote.retention]]

ダウンロード完了から Mac にファイル本体を残す時間を指定します。接続全体には `keep_days`（0〜36500日）か `keep_minutes`（0〜52560000分）のどちらかを使います。両方省略すると無期限です。`0` は使用後、次の期限確認で解放します。

dimhop は起動中に15秒間隔で期限を確認します。期限を過ぎ、接続先に同じ内容があることを確認できたファイルから、Mac のコピーを解放します。名前とフォルダ構造は残り、次に開くと再取得します。

プレビューや内蔵エディタで使用中のファイル、未送信の編集は保持します。オフライン、低電力モード、同期を停止した接続では、再開後に確認します。

```toml
[[remote]]
id = "studio"
type = "sftp"
host = "studio.example.net"
user = "artist"
remote_path = "/data"
keep_days = 90

[[remote.retention]]
path = "work"
keep_minutes = 5

[[remote.retention]]
path = "work/published"
# この配下は無期限
```

| ファイル | この例での保持期間 |
| --- | --- |
| `work/client/report.pdf` | 5分 |
| `work/published/final.pdf` | 無期限 |
| `workshop/report.pdf` | 90日 |

`path` は共有ルートからの相対ディレクトリです。配下に継承し、最も深い一致を優先します。大小文字を区別します。空の要素、先頭・末尾の `/`、`.`、`..`、同じパスの重複はエラーです。
