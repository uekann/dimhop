# TOML の書き方

設定は `~/.config/dimhop/config.toml` にあります。アプリメニューから編集用のファイルと、全項目が入った既定の設定例を開けます。保存すると再読込されます。エラーがある場合は設定画面に理由を表示し、その間は直近の有効な設定で動きます。

## サイドバー

`[sidebar].groups` にグループ名を表示順で並べます。`[[sidebar.place]]` は1件ずつ書き、ブロックの順序がグループ内の順序になります。行を移す、名前を変える、ブロックを外す、という操作で構成を変更できます。`icon` は SF Symbols 名で、`key` は任意のジャンプキーです。

```toml
[sidebar]
visible = true
groups = ["作業", "接続先"]

[[sidebar.place]]
name = "プロジェクト"
path = "~/Projects"
group = "作業"
icon = "hammer"
key = "gp"

[[sidebar.place]]
name = "iCloud Drive"
source = "icloud"
group = "接続先"
icon = "icloud"

[[sidebar.place]]
source = "remotes"
group = "接続先"

[[sidebar.place]]
source = "volumes"
group = "接続先"
```

`source = "icloud"` は `general.icloud_path` のフォルダを指します。`remotes` は有効な同期先、`volumes` は外部メディアやマウント済みのボリュームをその位置に追加します。どちらも `icon` を指定すると表示される項目に共通のアイコンを適用します。

## その他の設定

| テーブル | 主な項目 |
| --- | --- |
| `[general]` | `start_directory`、`show_hidden`、`zoxide_path`、`zoxide_data_dir`、`rclone_path`、`icloud_path` |
| `[tabs]` | `new_tab_layout` と `new_window_layout`。値は `single`、`right`、`down` |
| `[appearance]` | `scheme` は `system`、`light`、`dark`。`default_view` は `list`、`columns` |
| `[appearance]` の表示調整 | `font_name`、`font_size`（9〜30）、`list_text_color`、`list_background_color`（どちらも `"#RRGGBB"`）、`alternating_rows`、`file_icons` |
| `[sync]` | `interval_seconds` は定期再試行の間隔。1〜3600 秒 |
| `[[remote]]` | [同期設定](sync.md)を参照 |
| `[jumps]` | `gp = "~/Projects"` のようにキーに移動先を設定 |
| `[keybindings]`、`[visual_keybindings]` | [割り当て可能な操作](keybindings.md)を参照 |
