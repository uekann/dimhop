# キーバインドに割り当てられる操作

`[keybindings]` にキーと下表の操作名を書きます。指定したキーだけが変わります。`[visual_keybindings]` はビジュアル選択中に優先されます。

```toml
[keybindings]
"Cmd+Ctrl+Shift+D" = "remove_local_copy"
"Cmd+Ctrl+U" = "upload_now"
"gT" = "previous_tab"

[visual_keybindings]
"Space" = "visual_mark"
"Escape" = "leave_visual"
```

修飾キーは Cmd、Ctrl、Option、Shift の順で指定します。大文字の `V` は Shift+V です。`gg` のような連打も割り当てられます。既定のキーは [設定ファイル](defaults.md)にコメントで載っています。

| 操作名 | 動作 |
| --- | --- |
| `none` | そのキーの割り当てを解除 |
| `parent` | 上のフォルダ |
| `down` | 下を選択 |
| `up` | 上を選択 |
| `open` | 開く |
| `search` | フォルダ内を検索… |
| `command` | コマンドを入力… |
| `jump` | zoxide で移動… |
| `help` | キーボードショートカット |
| `back` | 戻る |
| `forward` | 進む |
| `rename` | 名前を変更… |
| `refresh` | 再読み込み |
| `location` | フォルダへ移動… |
| `copy` | コピー |
| `paste` | 項目をペースト |
| `trash` | ゴミ箱に入れる |
| `duplicate` | 複製 |
| `preview` | クイックルック |
| `download` | ダウンロード |
| `remove_local_copy` | ローカルのコピーを削除 |
| `upload_now` | 今すぐアップロード |
| `first_item` | 最初の項目を選択 |
| `last_item` | 最後の項目を選択 |
| `leave_visual` | ビジュアル選択を終了 |
| `info` | 情報を見る |
| `new_window` | 新規ウインドウ |
| `move_here` | 項目をここに移動 |
| `previous_tab` | 前のタブを表示 |
| `next_tab` | 次のタブを表示 |
| `first_tab` | 最初のタブを表示 |
| `last_tab` | 最後のタブを表示 |
| `new_tab` | 新規タブ |
| `close_tab` | 閉じる |
| `new_folder` | 新規フォルダ… |
| `toggle_hidden` | 隠しファイルを表示 |
| `new_file` | 新規ファイル… |
| `copy_path` | パスをコピー |
| `open_with` | このアプリケーションで開く… |
| `split_right` | 右に分割 |
| `split_down` | 下に分割 |
| `close_pane` | ペインを閉じる |
| `focus_next_pane` | 次のペインに移動 |
| `new_tab_split_right` | 左右に分割した新規タブ |
| `new_tab_split_down` | 上下に分割した新規タブ |
| `open_in_new_tab` | 新規タブで開く |
| `open_in_other_pane` | 別のペインで開く |
| `copy_to_other_pane` | 別のペインにコピー |
| `move_to_other_pane` | 別のペインに移動 |
| `toggle_sidebar` | サイドバーを表示 |
| `toggle_path_bar` | パスバーを表示 |
| `toggle_status_bar` | ステータスバーを表示 |
| `select_all` | すべてを選択 |
| `deselect_all` | 選択を解除 |
| `reveal_in_finder` | Finder に表示 |
| `pane_left` | 左のペインへ移動 |
| `pane_down` | 下のペインへ移動 |
| `pane_up` | 上のペインへ移動 |
| `pane_right` | 右のペインへ移動 |
| `focus_sidebar` | サイドバーへ移動 |
| `visual_select` | ビジュアル選択 |
| `visual_mark` | 選択を固定／項目を切り替え |
| `view_list` | リスト表示 |
| `view_columns` | カラム表示 |
| `toggle_file_icons` | ファイルアイコンを表示 |
