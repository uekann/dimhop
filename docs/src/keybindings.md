# キーの書き方と全操作

変更したい操作の行を `~/.config/dimhop/config.toml` で編集します。左に操作名、右にキーを一つ、または配列で指定します。`?` で今の割り当てを確認できます。

```toml
[keybindings]
open = ["l", "Right", "Cmd+O"]
upload_now = "Cmd+Ctrl+U"
previous_tab = ["gT", "Ctrl+Shift+Tab"]
remove_local_copy = []  # キーの割り当てを外す

[visual_keybindings]
visual_mark = "Space"
leave_visual = ["Escape", "Ctrl+["]
```

行を消すかコメントにしても割り当てを外せます。同じテーブル内でキーが重複すると設定エラーになります。

## キーの書き方

| 入力 | TOML の右辺 | 規則 |
| --- | --- | --- |
| 文字・記号 | `"j"`、`"V"`、`"/"`、`":"` | 入力する文字を書く。大小を区別 |
| 同時押し | `"Cmd+Option+Shift+P"` | `Cmd` → `Ctrl` → `Option` → `Shift` の順。最後の英字は大文字 |
| 特殊キー | `"Escape"`、`"F2"`、`"Cmd+Delete"` | 下表の名前を使う。Esc と `"Ctrl+["` は個別に指定 |
| 順に押す | `"gg"`、`"gT"` | 2打目を0.8秒以内に入力。先頭に単独操作を割り当てない |
| 修飾キーから続けて押す | `"Ctrl+W v"` | Ctrl+W を離して v。2打の間に半角スペース |

| 種類 | 使えるキー名 |
| --- | --- |
| 確定・移動 | `Return`、`Tab`、`Space`、`Escape` |
| 削除・名前変更 | `Delete`（後退削除）、`ForwardDelete`、`F2` |
| 位置 | `Home`、`End`、`PageUp`、`PageDown`、`Left`、`Right`、`Up`、`Down` |

通常の一覧は `[keybindings]`。ビジュアル選択は `[visual_keybindings]` を先に参照します。検索欄・エディタに入力中はその入力先がキーを受け取ります。場所へのジャンプは `[jumps]` に書けます。[TOML リファレンス](configuration.md)

## プレビューと選択画面の操作名

この2つのテーブルは、修飾キーを含む1打の割り当てに対応します。ギャラリーで一覧を操作中は一覧のキーが有効です。

```toml
[preview_keybindings]
play_pause = ["Space", "p"]
fit = ["0", "Cmd+0"]

[picker_keybindings]
up = ["k", "Up"]
down = ["j", "Down"]
accept = ["l", "Return"]
cancel = ["Escape", "Ctrl+["]
```

| テーブル | 操作名 | 動作 |
| --- | --- | --- |
| `preview_keybindings` | `up`・`down`、`left`・`right` | 前後の画像・ページ。動画の左右は前後10秒 |
| | `zoom_in`・`zoom_out`、`fit` | 拡大・縮小、全体が収まる倍率 |
| | `fullscreen`、`close`、`play_pause` | 全画面切替、閉じる・全画面から戻る、再生・停止 |
| `picker_keybindings` | `up`・`down`、`accept`・`cancel` | アプリやペインの候補を選択、確定・取消 |
| | `choose_number` | ペイン番号の数字キー（1〜9） |

以下はファイル一覧・ビジュアル選択に割り当てられる全操作です。配布時のキーで操作を探すには早見表を開いてください。[操作の早見表](usage.md) · [プレビューのキー](media.md)

## 移動と検索

| 操作名 | 動作 |
| --- | --- |
| `parent` | 上のフォルダ |
| `down` | 下を選択 |
| `up` | 上を選択 |
| `open` | 開く |
| `first_item` | 最初の項目を選択 |
| `last_item` | 最後の項目を選択 |
| `back` | 戻る |
| `forward` | 進む |
| `search` | フォルダ内を検索… |
| `clear_search` | 検索を解除。既定は Esc または `Ctrl+[` |
| `location` | フォルダへ移動… |
| `jump` | zoxide で移動… |
| `command` | コマンドを入力… |
| `refresh` | 再読み込み |
| `help` | キーボードショートカット |

## ファイル操作・転送

| 操作名 | 動作 |
| --- | --- |
| `new_file` | 新規ファイル… |
| `new_folder` | 新規フォルダ… |
| `rename` | 名前を変更… |
| `info` | 情報を見る |
| `open_with` | このアプリケーションで開く… |
| `share` | 選択した項目を macOS の共有画面で開く。AirDrop などの共有先を選べる |
| `preview` | 設定したクイックプレビューを開閉 |
| `copy` | ファイルをコピーする |
| `copy_path` | パスをコピー |
| `cut` | 移動元を記録する。次のペーストで移動 |
| `paste` | 項目をペースト |
| `move_here` | 項目をここに移動 |
| `delete_to_register` | 削除して保持。元の場所から消え、`p` で復元または移動 |
| `duplicate` | 複製 |
| `trash` | 確認後に削除。ローカルはゴミ箱、ミラー上のリモート項目は完全削除 |
| `extract` | 選択した ZIP・tar アーカイブを現在のフォルダに展開 |
| `download` | ダウンロード |
| `open_trash` | ゴミ箱を開く |
| `empty_trash` | ゴミ箱を表示中、確認後に中身を完全削除 |
| `keep_local` | 選択したリモートファイルの「この Mac に保持」を切り替える |
| `remove_local_copy` | ローカルのコピーを削除 |
| `upload_now` | 今すぐアップロード |
| `reveal_in_finder` | Finder に表示 |
| `eject` | 選択中の外部ボリュームまたはマウント済み共有を取り出す（⌘E） |

## 選択と一覧表示

| 操作名 | 動作 |
| --- | --- |
| `visual_select` | ビジュアル選択 |
| `visual_mark` | 選択を固定／項目を切り替え |
| `leave_visual` | ビジュアル選択を終了 |
| `select_all` | すべてを選択 |
| `deselect_all` | 選択を解除 |
| `view_list` | リスト表示 |
| `view_columns` | カラム表示 |
| `toggle_hidden` | 隠しファイルを表示 |
| `toggle_file_icons` | ファイルアイコンを表示 |
| `focus_sidebar` | サイドバーへ移動 |
| `toggle_sidebar` | サイドバーを表示 |
| `toggle_path_bar` | パスバーを表示 |
| `toggle_status_bar` | ステータスバーを表示 |

## タブとウインドウ

| 操作名 | 動作 |
| --- | --- |
| `new_tab` | 新規タブ |
| `close_tab` | 閉じる |
| `new_window` | 新規ウインドウ |
| `previous_tab` | 前のタブを表示 |
| `next_tab` | 次のタブを表示 |
| `first_tab` | 最初のタブを表示 |
| `last_tab` | 最後のタブを表示 |
| `new_tab_split_right` | 左右に分割した新規タブ |
| `new_tab_split_down` | 上下に分割した新規タブ |
| `open_in_new_tab` | 新規タブで開く |
| `tab_to_window` | タブを新規ウインドウに移す |

## ペインの分割・移動・サイズ

| 操作名 | 動作 |
| --- | --- |
| `split_right` | 右に分割 |
| `split_down` | 下に分割 |
| `close_pane` | ペインを閉じる |
| `focus_next_pane` | 次のペインに移動 |
| `pane_left` | 左のペインへ移動 |
| `pane_down` | 下のペインへ移動 |
| `pane_up` | 上のペインへ移動 |
| `pane_right` | 右のペインへ移動 |
| `open_in_other_pane` | 別のペインで開く |
| `copy_to_other_pane` | 別のペインにコピー |
| `move_to_other_pane` | 別のペインに移動 |
| `pane_to_tab` | ペインを新規タブに移す |
| `tab_to_pane_right` | タブを隣のタブの右ペインにする |
| `tab_to_pane_down` | タブを隣のタブの下ペインにする |
| `swap_pane_left` | 左のペインと入れ替える |
| `swap_pane_down` | 下のペインと入れ替える |
| `swap_pane_up` | 上のペインと入れ替える |
| `swap_pane_right` | 右のペインと入れ替える |
| `narrow_pane` | ペインの幅を縮める |
| `widen_pane` | ペインの幅を広げる |
| `grow_pane` | ペインの高さを広げる |
| `shrink_pane` | ペインの高さを縮める |
