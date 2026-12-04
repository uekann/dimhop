# 実装の構成と同期の流れ

Swift のクラス・構造体・列挙型・アクターから、構成と処理に関わるメンバーを抜粋しています。引数ラベルや `async throws` など、シグネチャの一部を省略しています。クラス図の黒ひし形は合成、実線の矢印は保持する参照・値、破線の矢印は生成や呼び出しによる依存を示します。

## ターゲットと機能の境界

アプリは機能別に配置し、画面や通信方式から独立して検証したい処理にはポートとアダプターを使います。SwiftPM の `DimhopCore` は Foundation にだけ依存します。`Dimhop` がこれを利用し、macOS の File Provider 拡張とアプリは別のターゲットとして `ProviderBridge` を共有します。[Ports and Adapters の原典](https://alistair.cockburn.us/hexagonal-architecture)

| 配置 | 責務 |
| --- | --- |
| `Sources/DimhopCore` | フォルダの移動履歴、選択範囲、転送の優先順位と同一取得要求の共有、ファイルの版の比較、読み取り専用キャッシュをいつ表示・更新するか |
| `Sources/Dimhop/App`・`Configuration` | 起動時の組み立て、メニュー、TOML の読み込みとキー割り当て |
| `Browser`・`Workspace` | 一覧とファイル操作、ウインドウ・タブ・ペイン・サイドバー |
| `Preview`・`Editor` | 読み取り専用のメディア表示、編集と保存 |
| `Sync` | 同期の調整、取得順、一覧キャッシュ、同期記録、転送のインターフェース |
| `Adapters/Storage`・`Adapters/System`・`Adapters/FileProvider` | rclone・rsync・NFS、OS サービス、Finder との接続 |

たとえば `CachedPreview` は `PreviewFileAccess` にローカルの版と再検証を問い合わせます。画面への初回通知はローカルで完結し、再検証後にファイルの版が変わった場合だけ再通知します。`SyncCoordinator` がこのポートを実装し、受領記録の照合や通信は既存の `SyncEngine` と同じ経路を使います。テストではこの境界で応答の遅延・失敗・取り消しを制御できます。

## ウインドウとタブ

[![ウインドウ、タブ、設定、プレビューの UML クラス図](architecture/window-classes.svg)](architecture/window-classes.svg)

`DimhopApplication` がアプリ共通の `ConfigurationStore` と `SyncCoordinator` を保持します。各 `BrowserWindow` の `tabs` が `PaneWorkspace` の配列です。`WorkspaceHost.mounted` はその中から現在表示するタブを参照します。`FilePane` ごとに `BrowserModel` があり、アプリ共通の同期コーディネータを弱参照します。 [Mermaid ソース](architecture/window-classes.mmd)

## ペインの分割ツリー

[![PaneWorkspace、Slot、Node、PaneSplit の UML クラス図](architecture/pane-classes.svg)](architecture/pane-classes.svg)

`PaneWorkspace.root` は `Slot` です。各 `Slot` に入る `Node` は `pane`、`media`、`split` のいずれかです。`split` が持つ2つの `Slot` に同じ型の `Node` が入るため、分割を任意の深さにできます。分割プレビューを全画面にすると、元のツリーとメディアを外した位置を `fullScreenLayout` に保持します。ペインの入れ替え、タブへの切り出し、別のタブとの結合では既存のコントローラを移し、履歴とプレビュー状態を保ちます。 [Mermaid ソース](architecture/pane-classes.mmd)

## 同期ジョブと永続データ

[![SyncCoordinator、SyncEngine、SyncJournal、FileStamp の UML クラス図](architecture/sync-classes.svg)](architecture/sync-classes.svg)

`SyncCoordinator` がメインアクター上で接続先ごとのタスク、進捗、一覧を管理し、`SyncEngine` が接続先専用の `RcloneSession` を通じて `RcloneDaemon` に操作を依頼します。NFS は `NFSShare` が準備したマウントをデーモンから利用します。rsync デーモン接続では `RsyncTransport` が同じインターフェースで macOS の rsync を呼びます。rclone のジョブは `_async` で開始し、`job/status` で結果を受け取り、中断時は `job/stop` を送ります。`RemoteInventory` がファイル一覧、直下・再帰一覧の取得日時を原子的にディスクへ記録します。`SyncJournal.Entry` に最後に確認したローカルとリモートの `FileStamp` を保存し、それぞれの現在値との差で転送や競合を判定します。通常の一覧取得ではリモートにだけある項目のメタデータを表示します。ファイル本体を取得した時は別途 `DownloadReceipt` を保存し、次の同期でジャーナルに取り込みます。 [Mermaid ソース](architecture/sync-classes.mmd)

[![同期ジョブの開始、rclone の実行、完了または停止を示す UML シーケンス図](architecture/sync-sequence.svg)](architecture/sync-sequence.svg)

同期ジョブは空き枠の範囲内で接続先ごとに並行します。一覧を表示しているフォルダの読み込みは `browse` → `listDirectory` の別経路です。ローカルコピーの削除は、ローカルにあるジャーナルまたは取得記録とファイルのメタデータを比較します。 [Mermaid ソース](architecture/sync-sequence.mmd)

## オンデマンド取得と動画プレビュー

[![ダウンロードの要求共有、優先順、動画キャッシュの UML クラス図](architecture/download-classes.svg)](architecture/download-classes.svg)

`DownloadRequests<Key>` が同じキーの取得を一つのタスクにまとめ、`DownloadReadQueue` がリモート読み込みの開始順を制御します。ネイティブ iCloud Drive の本体取得は `ICloudTransfers` が macOS に依頼します。SFTP・SMB などのミラーの動画では、`SyncEngine` がHTTP Range 読み込みとインストールのクロージャを `RemoteVideoSource` に渡します。 [Mermaid ソース](architecture/download-classes.mmd)

[![リモート動画の範囲読み込み、プレビュー終了後の残りの取得を示す UML シーケンス図](architecture/video-sequence.svg)](architecture/video-sequence.svg)

`RemoteVideoSource` は `chunks` と一時ファイルを使って取得済みの範囲を管理し、AVKit に必要な範囲を返します。最後のプレビューが閉じると、`SyncCoordinator` が不足分を優先度 `.background` で取得します。全範囲が揃いリモートのメタデータを確認できたら、ミラーに公開します。 [Mermaid ソース](architecture/video-sequence.mmd)


複数画像は ImagePreviewQueue がページ順と現在位置を管理します。ページが変わると未完の読み込みを取り消し、選んだ画像を先に取得します。用意できた画像は元のページに表示し、セット全体で一つの DownloadOperation を共有します。

## Finder からの読み書き

[![File Provider 拡張、XPC サービス、dimhop 本体と rclone の UML シーケンス図](architecture/provider-sequence.svg)](architecture/provider-sequence.svg)

`ProviderHost` が有効な ID ごとに `NSFileProviderDomain` を登録し、そのドメイン限定の `NSFileProviderService` に接続します。拡張と本体が互いの署名を検証した後、拡張から同じ接続を通じてルートの属性を問い合わせます。応答を確認すると、そのドメインの再列挙を通知します。資格情報と `RcloneSession` は本体が保持します。[Mermaid ソース](architecture/provider-sequence.mmd)

`ProviderCatalog` はパスと Finder の識別子を対応づけ、同じ接続先での名前変更を追跡します。macOS が背景で取得する working set には、ルート直下と列挙済みのフォルダの項目を返します。まだ一覧を確認できないフォルダの項目は保持します。接続先が変わると新しい一覧に識別子を割り当て、旧識別子の取り消しを `ProviderEnumerator` が変更として通知します。macOS がその通知のアンカーを次の要求で返すまで、取り消し情報を保存します。[Apple の File Provider 同期仕様](https://developer.apple.com/documentation/fileprovider/synchronizing-the-file-provider-extension)

ファイル本体の取得は接続 ID とパスごとに `DownloadRequests` が共有します。Finder から要求された版と一致するかを `SyncEngine` が受領記録または同期記録で照合します。dimhop から先に取得すると、`ProviderHost` は macOS にその項目のダウンロードを要求し、拡張へローカルの内容を渡します。接続時には macOS の materialized set を取得し、版が一致する保存済みファイルを照合します。ファイルを照合するスレッドでは、プレースホルダの読み出しによるダウンロードを無効にしています。[Apple のダウンロード要求 API](https://developer.apple.com/documentation/fileprovider/nsfileprovidermanager/requestdownloadforitem(withidentifier:requestedrange:))
