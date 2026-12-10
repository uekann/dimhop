# 実装の構成と同期の流れ

クラス図の黒いひし形は合成、実線の矢印は保持、破線は呼び出しや生成による依存です。図はクリックで拡大できます。

## ターゲットと機能の境界

| 配置 | 責務 |
| --- | --- |
| `Sources/DimhopCore` | 移動履歴、範囲選択、転送要求の共有と優先順位、版の比較、キャッシュ済みプレビューの更新。Foundation のみに依存 |
| `Sources/Dimhop/App`・`Configuration` | アプリの組み立て、メニュー、TOML とキー割り当て |
| `Browser`・`Workspace` | 一覧とファイル操作、ウインドウ・タブ・ペイン |
| `Preview`・`Editor` | メディアの表示、テキストの編集と保存 |
| `Sync` | 同期計画、転送調整、一覧と同期記録 |
| `Adapters/Storage`・`Adapters/System`・`Adapters/FileProvider` | rclone・rsync・NFS、macOS、Finder への接続 |
| `ProviderBridge` | 別プロセスのアプリ本体と File Provider 拡張が共有する通信の取り決め |
| `CRemoveFile` | ゴミ箱を空にするときに使う macOS の `removefileat` を Swift から呼ぶためのシステムヘッダー |

`CachedPreview` は `PreviewFileAccess` を通して保存済みの内容を返し、非同期で版を照合します。実装を担う `SyncCoordinator` は `SyncEngine` を使い、変更があれば画面に再通知します。[Ports and Adapters の原典](https://alistair.cockburn.us/hexagonal-architecture)

## ウインドウとタブ

[![ウインドウ、タブ、設定、プレビューの UML クラス図](architecture/window-classes.svg)](architecture/window-classes.svg)

`DimhopApplication` が設定と同期を共有し、`BrowserWindow.tabs` がタブごとの `PaneWorkspace` を保持します。`WorkspaceHost.mounted` は表示中のタブ、各 `FilePane` の `BrowserModel` は一覧と選択を管理します。[Mermaid ソース](architecture/window-classes.mmd)

## ペインの分割ツリー

[![PaneWorkspace、Slot、Node、PaneSplit の UML クラス図](architecture/pane-classes.svg)](architecture/pane-classes.svg)

`PaneWorkspace.root` から `Slot` をたどります。中身は一覧・メディア・2つの子を持つ分割のいずれかです。ペイン移動ではコントローラごと移し、履歴と選択を保ちます。全画面の間は `fullScreenLayout` が元の位置を記録します。[Mermaid ソース](architecture/pane-classes.mmd)

## 同期ジョブと永続データ

[![SyncCoordinator、SyncEngine、SyncJournal、FileStamp の UML クラス図](architecture/sync-classes.svg)](architecture/sync-classes.svg)

| 型 | 管理するもの |
| --- | --- |
| `SyncCoordinator` | 接続ごとのタスク、一覧、進捗。最大3接続を並行処理 |
| `SyncEngine` | 接続ごとの `RcloneSession`。NFS は `NFSShare` のマウント、rsync は `RsyncTransport` を使用 |
| `RemoteInventory` | ファイル一覧と取得時刻。ディスクへ原子的に保存 |
| `SyncJournal.Entry` | 最後に同期したローカル・リモート両方の `FileStamp`。現在値との比較で転送や競合を判断 |
| `DownloadReceipt` | 本体を取得したときの版。次の同期でジャーナルに反映 |

[同期クラス図の Mermaid ソース](architecture/sync-classes.mmd)

[![同期ジョブの開始から完了・停止までの UML シーケンス図](architecture/sync-sequence.svg)](architecture/sync-sequence.svg)

rclone の転送は `_async` で開始し、`job/status` で追跡、`job/stop` で中断します。閲覧時は `browse` → `listDirectory`。ローカルコピーの解放では保存済みの同期・取得記録を照合します。[Mermaid ソース](architecture/sync-sequence.mmd)

## オンデマンド取得と動画

[![ダウンロード要求の共有、優先順、動画キャッシュの UML クラス図](architecture/download-classes.svg)](architecture/download-classes.svg)

`DownloadRequests` が同じ項目の要求をまとめ、`DownloadReadQueue` が取得順を決めます。iCloud Drive の本体取得は `ICloudTransfers` が macOS に依頼します。複数画像は `ImagePreviewQueue` が選択中のページを優先し、一操作の進捗を共有します。[Mermaid ソース](architecture/download-classes.mmd)

[![リモート動画の範囲取得とプレビュー終了後のダウンロードを示す UML シーケンス図](architecture/video-sequence.svg)](architecture/video-sequence.svg)

`RemoteVideoSource` は取得済み範囲を記録し、AVKit が求めた部分を返します。最後のプレビューを閉じると `SyncCoordinator` が不足分を低優先度で取得し、版の照合後にミラーへ保存します。[Mermaid ソース](architecture/video-sequence.mmd)

## Finder からの読み書き

[![File Provider 拡張、XPC、dimhop 本体、rclone の UML シーケンス図](architecture/provider-sequence.svg)](architecture/provider-sequence.svg)

1. `ProviderHost` が接続 ID ごとに `NSFileProviderDomain` を登録します。拡張と本体は署名を相互検証し、ドメイン専用の `NSFileProviderService` で接続します。資格情報は本体が保持します。[Mermaid ソース](architecture/provider-sequence.mmd)
2. `ProviderCatalog` が Finder の識別子とパスを対応づけます。working set はルートと列挙済みフォルダです。接続先が変わると旧識別子の取り消しを通知し、macOS が受領するまで保存します。[Apple の変更通知](https://developer.apple.com/documentation/fileprovider/synchronizing-the-file-provider-extension)
3. `DownloadRequests` が Finder と dimhop の要求を共有します。`SyncEngine` は要求された版を照合し、保存済みの内容を提供します。再接続時は macOS の materialized set と手元の版を比較します。[Apple のダウンロード要求 API](https://developer.apple.com/documentation/fileprovider/nsfileprovidermanager/requestdownloadforitem(withidentifier:requestedrange:))
