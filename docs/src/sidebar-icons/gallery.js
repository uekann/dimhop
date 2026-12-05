(() => {
    const gallery = document.getElementById("sidebar-symbols");
    const data = document.getElementById("sidebar-symbol-data");
    if (!gallery || !data) return;

    const catalog = JSON.parse(data.dataset.catalog);
    const { symbols, groups, featured } = catalog;
    const form = gallery.querySelector("form");
    const { query, category } = form.elements;
    const grid = gallery.querySelector(".symbol-grid");
    const summary = gallery.querySelector(".symbol-summary");
    const empty = gallery.querySelector(".symbol-empty");
    const pageNumber = gallery.querySelector(".symbol-page");
    const previous = gallery.querySelector('[data-step="-1"]');
    const next = gallery.querySelector('[data-step="1"]');
    const status = gallery.querySelector(".symbol-status");
    const fallback = gallery.querySelector(".symbol-fallback");
    const columns = 64, cell = 24, perPage = 96;

    if (data.dataset.png) {
        const bytes = Uint8Array.from(atob(data.dataset.png), char => char.charCodeAt(0));
        const url = URL.createObjectURL(new Blob([bytes], { type: "image/png" }));
        gallery.style.setProperty("--symbol-sheet", `url("${url}")`);
        gallery.style.setProperty("--symbol-sheet-size",
            `${columns * cell}px ${Math.ceil(symbols.length / columns) * cell}px`);
        gallery.classList.add("has-previews");
    } else {
        gallery.querySelector(".symbol-names-only").hidden = false;
    }
    data.remove();

    for (const [value, label] of Object.entries(groups)) {
        category.add(new Option(label, value));
    }
    const normalize = text => text.normalize("NFKC").toLowerCase();
    const keywords = symbols.map(([name, categories, words]) =>
        normalize([name, ...categories.map(value => groups[value]), words].join(" ")));
    const ranks = new Map(featured.map((name, i) => [name, i]));
    const rank = i => ranks.get(symbols[i][0]) ?? featured.length;
    const missing = new Set(catalog.unavailable);
    const ordered = symbols.map((_, i) => i).filter(i => !missing.has(i))
        .sort((a, b) => rank(a) - rank(b) || a - b);
    const number = new Intl.NumberFormat("ja-JP");
    let page = 0;
    let matches = [];
    let messageTimer;

    function render() {
        const start = page * perPage;
        const indices = matches.slice(start, start + perPage);
        const pages = Math.max(1, Math.ceil(matches.length / perPage));
        const range = indices.length ? `（${number.format(start + 1)}–${number.format(start + indices.length)}件目）` : "";
        summary.textContent = `${number.format(matches.length)}件${range}`;
        empty.hidden = indices.length > 0;
        pageNumber.textContent = `${page + 1} / ${pages}`;
        previous.disabled = page === 0;
        next.disabled = page + 1 >= pages;

        const cards = document.createDocumentFragment();
        for (const index of indices) {
            const name = symbols[index][0];
            const button = document.createElement("button");
            button.type = "button";
            button.className = "symbol-card";
            button.dataset.name = name;
            button.setAttribute("aria-label", `${name} の設定をコピー`);
            button.title = `icon = "${name}"`;
            const image = document.createElement("span");
            image.className = "symbol-glyph";
            image.setAttribute("aria-hidden", "true");
            image.style.setProperty("--position", `${-(index % columns) * cell}px ${-Math.floor(index / columns) * cell}px`);
            const label = document.createElement("span");
            for (const segment of name.split(".")) {
                if (label.hasChildNodes()) label.append(".", document.createElement("wbr"));
                label.append(segment);
            }
            button.append(image, label);
            cards.append(button);
        }
        grid.replaceChildren(cards);
    }

    function filter() {
        const tokens = normalize(query.value).trim().split(/\s+/).filter(Boolean);
        matches = ordered.filter(i =>
            (!category.value || symbols[i][1].includes(category.value)) &&
            tokens.every(token => keywords[i].includes(token)));
        page = 0;
        fallback.hidden = true;
        render();
    }

    query.addEventListener("input", filter);
    category.addEventListener("change", filter);
    gallery.addEventListener("keydown", event => {
        if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === "f") {
            event.preventDefault();
            query.focus();
            query.select();
        }
    });
    form.addEventListener("submit", event => {
        event.preventDefault();
        grid.firstElementChild?.focus();
    });
    for (const button of [previous, next]) {
        button.addEventListener("click", () => {
            page += Number(button.dataset.step);
            render();
            grid.firstElementChild?.focus({ preventScroll: true });
            form.scrollIntoView({ block: "start" });
        });
    }
    grid.addEventListener("click", async event => {
        const button = event.target.closest(".symbol-card");
        if (!button) return;
        const line = `icon = "${button.dataset.name}"`;
        let copied = false;
        try {
            await navigator.clipboard.writeText(line);
            copied = true;
        } catch {
            fallback.value = line;
            fallback.hidden = false;
            fallback.focus();
            fallback.select();
            try { copied = document.execCommand("copy"); } catch { /* The line stays selected for ⌘C. */ }
        }
        if (copied) {
            fallback.hidden = true;
            button.focus({ preventScroll: true });
        }
        status.textContent = copied ? `${line} をコピーしました` : "選択中の設定行を ⌘C でコピーできます";
        clearTimeout(messageTimer);
        messageTimer = setTimeout(() => { status.textContent = ""; }, 2400);
    });
    filter();
})();
