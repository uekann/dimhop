# キーバインドに割り当てられる操作

初回起動時に作られる設定ファイルには、各操作に割り当てるキーが書かれています。左辺は操作名、右辺はキーを表す文字列、または複数のキーの配列です。同じ操作を変更するときは既存の行を編集してください。

```toml
[keybindings]
open = ["l", "Right", "Cmd+O"]
upload_now = "Cmd+Ctrl+U"
remove_local_copy = ["Cmd+Ctrl+Shift+D"]
previous_tab = ["gT", "Ctrl+Shift+Tab"]

[visual_keybindings]
visual_mark = "Space"
leave_visual = ["Escape", "Ctrl+["]
```

割り当てを外すには配列からそのキーを削除します。操作の行を削除する、行頭に `#` を付ける、または `open = []` と書くと、その操作の割り当ては空になります。同じテーブル内で一つのキーを複数回指定すると、設定エラーにどのキーが重複しているかが表示されます。

## キー名の組み立て方

| 入力したいもの | 右辺のキー文字列 | 規則 |
| --- | --- | --- |
| 小文字、Shift で打つ大文字 | `j`、`V` | 文字だけなら実際に入力される1文字を書く。`v` と `V` は別のキー |
| 記号 | `"/"`、`":"`、`"?"` | 記号を引用符で囲む。バックスラッシュを含むキーは TOML の単一引用符も使える |
| 修飾キーと英字 | `"Cmd+Ctrl+U"`、`"Cmd+Option+Shift+P"` | 使用する修飾キーを Cmd・Ctrl・Option・Shift の順に並べ、最後の英字を大文字にする。⌥ は Option |
| 名前のあるキー | `Escape`、`"Ctrl+Tab"`、`"Cmd+Delete"` | キー名は大文字・小文字まで表の通りにする |
| 2文字を順番に押す | `gg`、`gT` | 一覧で1文字、続けて0.8秒以内に2文字目を押す。先頭の文字は単独キーとして割り当てていない文字を使う |
| 修飾キーから始める連続入力 | "Ctrl+W v" | Ctrl+W を離してから0.8秒以内に v を押す。2打目の大文字・記号も区別する |

名前のあるキーは `Return`、`Tab`、`Space`、`Delete`（後退削除）、`ForwardDelete`、`Escape`、`F2`、`Home`、`End`、`PageUp`、`PageDown`、`Left`、`Right`、`Up`、`Down` です。Esc の代替を割り当てるときは `"Ctrl+["` も個別に指定します。

ファイル一覧のビジュアル選択では `[visual_keybindings]` が優先され、そこにないキーは `[keybindings]` を使います。場所へのジャンプには、通常操作と異なるキーを選ぶと衝突を避けられます。検索・名前入力・内蔵エディタにフォーカスがある間は、その入力欄やエディタがキーを受け取ります。

## プレビューと選択ダイアログ

`[preview_keybindings]` は通常プレビューにフォーカスがあるときのキーです。ギャラリーで一覧を操作している間は一覧のキーで項目を選べます。

| 操作名 | 動作 |
| --- | --- |
| `up` / `down` | 画像・PDF の前後のページへ移動。連続表示では上下に移動 |
| `left` / `right` | 単ページ表示の前・次。動画では10秒戻る・進む |
| `zoom_in` / `zoom_out` | 画像・PDF を拡大・縮小 |
| `fit` | ページや画像が領域に収まる倍率に戻す |
| `fullscreen` | 全画面を切り替える |
| `close` | 全画面から戻る、またはプレビューを閉じる |
| `play_pause` | 動画を再生・一時停止 |

`[picker_keybindings]` はアプリやペインを選ぶ画面で使用します。`up` / `down` は前後の候補、`accept` は確定、`cancel` は取り消しです。`choose_number` にはペイン番号として入力する数字キーを指定します。これらのテーブルには修飾キーを含む一打の割り当てを書きます。たとえば `play_pause = ["Space", "p"]` です。macOS メニューや文字入力欄・エディタの標準操作は各コンポーネントが扱います。[プレビューの操作](usage.md)

## 既定の選び方

ペインは Vim の Ctrl+W に続けて v / s で分割、h / j / k / l で移動、c で閉じます。H / J / K / L は dimhop では隣のペインとの交換です。gt / gT はタブ移動、Ctrl+O / Ctrl+I は履歴、v / V は項目単位のビジュアル選択です。ファイル一覧では n / N が新規ファイル／フォルダ、i が情報表示、b がサイドバーです。[Neovim のウインドウ操作](https://neovim.io/doc/user/windows.html)

## 操作名の一覧

| 操作名 | 動作 |
| --- | --- |
| `parent` | 上のフォルダ |
| `down` | 下を選択 |
| `up` | 上を選択 |
| `open` | 開く |
| `search` | フォルダ内を検索… |
| `clear_search` | 検索を解除。既定は Esc または `Ctrl+[` |
| `command` | コマンドを入力… |
| `jump` | zoxide で移動… |
| `help` | キーボードショートカット |
| `back` | 戻る |
| `forward` | 進む |
| `rename` | 名前を変更… |
| `refresh` | 再読み込み |
| `location` | フォルダへ移動… |
| `delete_to_register` | 削除して保持。元の場所から消え、`p` で復元または移動 |
| `cut` | 移動元を記録する。次のペーストで移動 |
| `copy` | ファイルをコピーする |
| `eject` | 選択中の外部ボリュームまたはマウント済み共有を取り出す（⌘E） |
| `extract` | 選択した ZIP・tar アーカイブを現在のフォルダに展開 |
| `paste` | 項目をペースト |
| `trash` | 確認後に削除。ローカルはゴミ箱、ミラー上のリモート項目は完全削除 |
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
| `pane_to_tab` | ペインを新規タブに移す |
| `tab_to_window` | タブを新規ウインドウに移す |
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
