# サイドバーのアイコン一覧

図柄を選ぶと `icon = "…"` をコピーできます。`config.toml` の追加先の `[[sidebar.place]]` に貼り付けてください。

```toml
[[sidebar.place]]
name = "写真"
path = "~/Pictures"
icon = "photo.on.rectangle"
```

シンボル名の一部（`folder` など）や、「写真」「開発」「NAS」で検索できます。「フォルダ・よく使う場所」にはサイドバーに使いやすい図柄をまとめています。使える図柄は macOS のバージョンによって異なります。[Apple の SF Symbols](https://developer.apple.com/sf-symbols/)

<link rel="stylesheet" href="sidebar-icons/gallery.css">
<section id="sidebar-symbols" aria-label="アイコンを探す">
  <form class="symbol-filters" role="search">
    <label>検索<input type="search" name="query" placeholder="folder、写真、NAS…" autocomplete="off"></label>
    <label>分類<select name="category"><option value="">すべて</option></select></label>
  </form>
  <p class="symbol-summary" aria-live="polite"></p>
  <p class="symbol-names-only" hidden>このガイドにはシンボル名を収録しています。絵柄は <a href="https://developer.apple.com/sf-symbols/">SF Symbols アプリ</a>で確認できます。</p>
  <p class="symbol-empty" hidden>一致するアイコンがありません。</p>
  <div class="symbol-grid"></div>
  <div class="symbol-pager">
    <button type="button" data-step="-1">前へ</button>
    <span class="symbol-page"></span>
    <button type="button" data-step="1">次へ</button>
  </div>
  <input class="symbol-fallback" aria-label="コピーする設定行" readonly hidden>
  <span class="symbol-status" role="status"></span>
  <noscript>一覧の検索とコピーには JavaScript を有効にしてください。</noscript>
</section>

<!-- dimhop-sidebar-symbol-data -->

<script defer src="sidebar-icons/gallery.js"></script>
