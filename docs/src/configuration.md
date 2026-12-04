# TOML リファレンス

アプリメニュー「TOML 設定を開く」で `~/.config/dimhop/config.toml` を編集します。保存すると約2秒で再読込され、`:reload` で明示的にも読み直せます。設定エラーは「設定…」に表示され、直前に読み込めた設定で動き続けます。初回の読み込みに失敗した場合は接続先なしで起動します。

`[general]` のような見出しから次の見出しまでが一つのテーブルです。`#` 以降はコメントです。文字列は引用符で囲み、数値や真偽値（`true`、`false`）には引用符を付けません。`[[remote]]` や `[[sidebar.place]]` は複数件書けます。最初のテーブルより前に最上位の設定を書きます。初回起動時に同梱のテンプレートを一度コピーします。保存したファイルが設定の全体です。以後はテンプレートからの補完を行いません。以下の「初期」または「既定」は配布時のファイルに入っている内容です。フォントや配色を省いた場合には macOS の標準描画を使います。[既定の設定ファイル](defaults.md)

## アプリアイコン · app_icon

最上位で `app_icon = "sage-white"` のように指定します。琥珀 `amber`、セージ `sage`、ブルーグレー `blue-gray`、ローズ `rose` の後ろに、背景色 `-black` または `-white` を付けます。既定は `amber-black`。設定画面からも変更でき、起動中の Dock と「dimhop について」に反映します。Finder のアプリ本体にはバンドルのアイコンが表示されます。

## 起動・外部コマンド · [general]

| キー | 値 | 動作・既定 |
| --- | --- | --- |
| `start_directory` | パス | 新規ウインドウの開始位置。既定は `"~"` |
| `show_hidden` | 真偽値 | 起動時に隠し項目を表示。既定は `false`。使用中は ⌘⇧. で切り替え |
| `zoxide_path` | 実行ファイルのパス | zoxide の場所。省略時は PATH と一般的なインストール先を検索 |
| `zoxide_data_dir` | ディレクトリのパス | zoxide のデータの場所。省略時は zoxide の環境設定に従う |
| `rclone_path` | 実行ファイルのパス | 省略時は dimhop.app 同梱版を使用。別の rclone を使う場合に指定する。指定先を実行できない場合は同期エラーになる |
| `icloud_path` | iCloud Drive のパス | 既定は `~/Library/Mobile Documents/com~apple~CloudDocs`。macOS の File Provider 共有ルートとの重複はエラー |

## タブ・ウインドウ · [tabs]

`new_tab_layout` は ⌘T、`new_window_layout` は ⌘N の初期配置です。どちらも既定は `"single"`。左右に2ペインなら `"right"`、上下なら `"down"` を指定します。既定に関係なく分割タブを作る操作名は `new_tab_split_right` と `new_tab_split_down` です。

## 一覧の外観 · [appearance]

| キー | 値と既定 |
| --- | --- |
| `scheme` | `"system"`（既定）、`"light"`、`"dark"` |
| `default_view` | `"list"`（既定）、`"columns"` |
| `file_icons` | `true`（既定）で種類アイコン、対応する画像・動画のサムネイルを表示。省略時はオフ |
| `font_name` | インストール済みフォントの名前。省略時はシステムフォント |
| `font_size` | 9〜30 pt。省略時はシステムの標準サイズ |
| `list_text_color` | `"#RRGGBB"`。省略時はシステム文字色 |
| `list_background_color` | `"#RRGGBB"`。省略時はシステム背景色 |
| `alternating_rows` | 初期は `true`。省略すると行の交互背景をオフ |

## サイドバー · [sidebar] と [[sidebar.place]]

`visible` は新規ウインドウのサイドバーの表示状態（既定 `true`）。`translucent` は背景の半透明表示（既定 `true`）。`false` で不透明になります。半透明表示は macOS の「透明度を下げる」に従います。`groups` は重複しない空でないグループ名の配列です。ブロックの順がグループ内での表示順になります。各項目の `group` を省略すると「よく使う項目」に入り、配列に未指定のグループは末尾に追加されます。表示項目は記述した `[[sidebar.place]]` だけです。すべて取り除けば一覧は空になります。`visible`、`translucent` を省略した場合はそれぞれオフです。

```toml
[sidebar]
visible = true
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
[[sidebar.place]]
source = "volumes"
group = "接続"
```

固定項目には表示名 `name` と `path` を指定します。動的項目には `source` を指定します。`"icloud"` は iCloud Drive、`"remotes"` は有効な接続先、`"volumes"` はマウントされたボリュームです。`icon` は SF Symbols の名前。`key` はその場所へ飛ぶキーです。`remotes` と `volumes` の表示名はシステムや接続設定から決まります。

## 場所に飛ぶ · [jumps]

サイドバーへ載せずにジャンプだけ定義できます。値は絶対パス、`~/` で始まるパス、または `~` です。同じキーをサイドバーの `key` と二重に定義するとエラーになります。

```toml
[jumps]
gw = "~/Work"
"Cmd+Shift+P" = "~/Projects"
```

## 操作の割り当て

| テーブル | 入力を受け取る場所 |
| --- | --- |
| `[keybindings]` | 通常のファイル一覧とアプリのメニュー操作 |
| `[visual_keybindings]` | ビジュアル選択。このテーブルにないキーでは一覧の割り当てを使用 |
| `[preview_keybindings]` | 画像、PDF、動画の内蔵プレビュー |
| `[picker_keybindings]` | 「このアプリケーションで開く」、ペインの選択など |

各行は `操作名 = ["キー", "別のキー"]` です。一つだけなら `upload_now = "Cmd+Ctrl+U"` とも書けます。行を外すと、そのスコープの割り当てが消えます。すべてコメントにしたファイルからは dimhop のキーバインド、ジャンプ、サイドバーの場所、同期先は登録されません。設定はメニューからも開けます。[キーの記法・操作の一覧](keybindings.md)

## プレビュー · [preview]

`image_layout` と `pdf_layout` でそれぞれ `"paged"`（既定、1枚ずつ）か `"continuous"`（縦に連続）を選びます。どちらも開いた直後は1枚が収まるサイズです。動画のキーボード操作には AVKit の標準コントロールを使います。

通常プレビューの open_in は "tab"（既定）で専用タブ、"split" では十分な幅がある単一ペインの右に画像・単一 PDF を開きます。動画や複数の PDF は専用タブです。Space の quick_mode は "gallery"（既定）で選択に追従するペイン、"panel" で独立した Quick Look パネルです。`quick_mode` を省いたときもパネルを開きます。

## テキスト編集 · [editor]

```toml
[editor]
command = "nano"
args = ["-l"]
font_size = 15
# font_name = "UDEV Gothic 35NF"
```

`command` は PATH 上の名前または実行ファイルの絶対パス。既定の "builtin" は標準エディタです。端末版には "vim"、"nvim"、"nano" などを指定します。`args` は引数の文字列配列（既定 `[]`）で、最後にファイルパスを渡します。シェルのパイプや変数展開は使いません。`font_name` を省略すると標準エディタはシステム等幅、端末版は Nerd Font 系を優先し、Powerline は同梱フォント、日本語はシステムフォントで補います。`font_size` は9〜30 pt、既定13です。

## 定期同期 · [sync]

`interval_seconds` は変更を再確認する間隔です。1〜3600の整数で、初期ファイルでは30秒です。省略すると定期タイマーを作りません。dimhop のファイル操作やファイルシステムの変更通知でもアップロードを予約します。間隔を短くすることは即時送信の前提条件ではありません。

## 接続先 · [[remote]]

1件ごとに以下のフィールドを書きます。保存場所は接続 ID で自動管理します。Finder の表示場所は File Provider の登録時に macOS が割り当てます。設定画面で実際のパスを確認できます。[接続例と Finder への登録](sync.md)

| キー | 必須条件・意味 |
| --- | --- |
| `id` | 必須。英数字で始まる1〜64字。以降は英数字・ハイフン・アンダースコア。大文字小文字を区別せず一意 |
| `name` | 表示名。既定は ID |
| `enabled` | 有効にするか。既定 `true` |
| `type` | 必須。`"sftp"`、`"smb"`、`"ftps"`、`"nfs"`、`"rsync"`、`"icloud"` |
| `host` | iCloud 以外で必須。ホスト名、IP アドレス、または OpenSSH の Host 別名 |
| `user` | ログイン名。SFTP の組み込み認証と FTPS で必須。OpenSSH は SSH 設定の User、SMB は認証方法、rsync はモジュールの指定に従う |
| `port` | 1〜65535。通常 SFTP は22、SMB は445、明示的 FTPS は21、暗黙的 FTPS は990、rsync は873。NFS は macOS が決定 |
| `remote_path` | 必須。SFTP・FTPS はログイン位置からのパスまたは絶対パス。SMB は共有名、rsync はモジュール名から開始。NFS はエクスポートの絶対パス。iCloud は Drive 内の相対パス |
| `auth` | SFTP は `auto`・`key`・`agent`・`password`・`openssh`。SMB は `auto`・`password`・`guest`・`kerberos`。FTPS と rsync は `auto`・`password`。既定は `auto`、`ssh_config` 指定時は `openssh` |
| `key_file` | SFTP の秘密鍵。組み込みの `auth = "key"` で必須。パスフレーズ付きの鍵は SSH エージェントに登録して `agent` を選べる |
| `known_hosts` | SFTP のホスト鍵照合ファイル。組み込みは既定で `~/.ssh/known_hosts`、OpenSSH は SSH 設定の UserKnownHostsFile に従う |
| `ssh_config` | SFTP の `openssh` で使う設定ファイル。省略すると macOS の `ssh` が通常の設定を読む |
| `domain` / `workstation` | SMB の NTLM ドメイン（既定 `WORKGROUP`）と、必要に応じてサーバーへ提示する端末名 |
| `kerberos_ccache` | SMB Kerberos 用のチケットキャッシュ。ファイルパス、`FILE:/path`、`DIR:/path`。省略時は rclone の既定または `KRB5CCNAME` |
| `spn` | SMB のサービスプリンシパル名。例 `cifs/files.example.net` |
| `tls_mode` | FTPS の `explicit`（既定、AUTH TLS）または `implicit`（接続開始時から TLS） |
| `ca_cert` | プライベート CA で署名した FTPS サーバーの CA 証明書（PEM）。通常はシステムの信頼設定を使う |
| `nfs_version` / `mount_port` | NFS バージョン（3 または 4、既定は自動）と、NFSv3 の mountd に固定ポートが必要な場合の指定 |
| `keep_days` | 0〜36500日。dimhop が取得したファイルの保持期間。0 は次回同期から期限判定、省略は期限なし。フォルダ構造を保持 |

認証パスワードは設定画面から接続先ごとにキーチェーンへ保存します。ファイルの種類ごとに開くアプリは、一覧でファイルを選んで `i` を押し「この形式を開くアプリ」で指定します。

## 同じリモートの中で保存期間を変える

接続全体には keep_days または keep_minutes を一つ指定します。日数は 0〜36500、分数は 0〜52560000 の整数です。両方省略すると無期限です。0 を指定すると次回以降の同期で、使用中などの保護が外れてから解放します。個別の規則は、対象の接続の直後、次の接続より前に書きます。

```toml
[[remote]]
id = "studio"
type = "sftp"
host = "studio.example.com"
user = "artist"
remote_path = "/data"
keep_days = 90

[[remote.retention]]
path = "work"
keep_minutes = 5

[[remote.retention]]
path = "work/published"
# ここから下は無期限
```

この例では work/client/report.pdf は5分、work/published/final.pdf は無期限、workshop/report.pdf は90日です。path は共有ルートからの相対ディレクトリで、大文字・小文字を区別し、最も深い一致を使います。絶対パス、末尾のスラッシュ、空の要素、ドットや二重ドット、同一パスの重複は設定エラーです。期限確認は同期時に行うため、オフライン中や同期停止中は遅れることがあります。期限を過ぎても既知の名前やフォルダ構造は残ります。
