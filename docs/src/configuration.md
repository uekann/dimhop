# TOML リファレンス

アプリメニュー「TOML 設定を開く」で `~/.config/dimhop/config.toml` を編集します。保存すると約2秒で再読込され、`:reload` で明示的にも読み直せます。設定エラーは「設定…」に表示され、直前に読み込めた設定で動き続けます。初回の読み込みに失敗した場合は接続先なしで起動します。

`[general]` のような見出しから次の見出しまでが一つのテーブルです。`#` 以降はコメントです。文字列は引用符で囲み、数値や真偽値（`true`、`false`）には引用符を付けません。`[[remote]]` や `[[sidebar.place]]` は複数件書けます。最初のテーブルより前に最上位の設定を書きます。初期ファイルには使用できる項目とキーがコメントも含めて入っています。[既定の設定ファイル](defaults.md)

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
| `file_icons` | `true`（既定）で種類アイコン、対応する画像・動画のサムネイルを表示 |
| `font_name` | インストール済みフォントの名前。省略時はシステムフォント |
| `font_size` | 9〜30 pt。省略時はシステムの標準サイズ |
| `list_text_color` | `"#RRGGBB"`。省略時はシステム文字色 |
| `list_background_color` | `"#RRGGBB"`。省略時はシステム背景色 |
| `alternating_rows` | 真偽値。省略時は独自の背景色を指定していなければ交互背景を使用 |

## サイドバー · [sidebar] と [[sidebar.place]]

`visible` は新規ウインドウのサイドバーの表示状態（既定 `true`）。`groups` は重複しない空でないグループ名の配列です。ブロックの順がグループ内での表示順になります。各項目の `group` を省略すると「よく使う項目」に入り、配列に未指定のグループは末尾に追加されます。`[sidebar]` を定義する場合は、表示する項目を列挙してください。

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

## 通常・ビジュアルのキー · [keybindings] と [visual_keybindings]

左辺が押すキー、右辺が操作名です。書いたキーだけ上書きします。たとえば `[keybindings]` に `"Cmd+Ctrl+U" = "upload_now"` を追加すると、選択項目をアップロードできます。ビジュアル選択中のキーは `[visual_keybindings]` に書きます。[修飾キー・記号・連打の記法と全操作](keybindings.md)

## プレビュー · [preview]

`image_layout` と `pdf_layout` でそれぞれ `"paged"`（既定、1枚ずつ）か `"continuous"`（縦に連続）を選びます。どちらも開いた直後は1枚が収まるサイズです。動画のキーボード操作には AVKit の標準コントロールを使います。

## テキスト編集 · [editor]

```toml
[editor]
command = "nano"
args = ["-l"]
font_size = 15
# font_name = "UDEV Gothic 35NF"
```

`command` は PATH 上の名前または実行ファイルの絶対パス。既定は `"vim"`。`args` は引数の文字列配列（既定 `[]`）で、最後にファイルパスを渡します。シェルのパイプや変数展開は使いません。`font_name` を省略すると Nerd Font 系を優先し、Powerline は同梱フォント、日本語はシステムフォントで補います。`font_size` は9〜30 pt、既定13です。

## 定期同期 · [sync]

`interval_seconds` は変更を再確認する間隔です。1〜3600の整数で既定は30秒です。dimhop のファイル操作やファイルシステムの変更通知でもアップロードを予約します。間隔を短くすることは即時送信の前提条件ではありません。

## 接続先 · [[remote]]

1件ごとに以下のフィールドを書きます。保存場所は接続 ID で自動管理します。Finder の表示場所は File Provider の登録時に macOS が割り当てます。設定画面で実際のパスを確認できます。[接続例と Finder への登録](sync.md)

| キー | 必須条件・意味 |
| --- | --- |
| `id` | 必須。英数字で始まる1〜64字。以降は英数字・ハイフン・アンダースコア。大文字小文字を区別せず一意 |
| `name` | 表示名。既定は ID |
| `enabled` | 有効にするか。既定 `true` |
| `type` | 必須。`"sftp"`、`"smb"`、`"icloud"` |
| `host` | SFTP・SMB で必須。ホスト名または IP アドレス |
| `user` | SFTP・SMB で必須。ログイン名 |
| `port` | 1〜65535。省略時は SFTP が22、SMB が445 |
| `remote_path` | 必須。SFTP は絶対パスまたはログイン位置からの相対パス、SMB は共有名から始まるパス、iCloud は Drive 内の相対パス。SFTP・iCloud の基点は空文字 |
| `domain` | SMB の認証ドメイン。省略時は rclone の既定 |
| `key_file` | SFTP 秘密鍵のファイルパス |
| `known_hosts` | SFTP の OpenSSH ホスト鍵照合ファイル。既定 `~/.ssh/known_hosts` |
| `keep_days` | 0〜36500日。dimhop が取得したファイルの保持期間。0 は次回同期から期限判定、省略は期限なし。フォルダ構造を保持 |

認証パスワードは設定画面から接続先ごとにキーチェーンへ保存します。ファイルの種類ごとに開くアプリは、一覧でファイルを選んで `i` を押し「この形式を開くアプリ」で指定します。
