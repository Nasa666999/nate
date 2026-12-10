enum MarkdownOutlineReading {
    static let style = """
        .markdown-outline {
          position: fixed;
          z-index: 1;
          inset-block-start: 6px;
          inset-inline-end: 6px;
          box-sizing: border-box;
          max-width: calc(100% - 12px);
          max-height: calc(100% - 12px);
          overflow: auto;
          overscroll-behavior: contain;
          border: 1px solid var(--line);
          border-radius: 6px;
          background: var(--paper);
          color: var(--text);
          font-size: .875rem;
        }
        .markdown-outline[open] { width: min(17rem, calc(100% - 12px)); }
        .markdown-outline summary {
          position: sticky;
          top: 0;
          background: var(--paper);
          cursor: pointer;
          padding: .3rem .5rem;
          font-weight: 600;
          overflow-wrap: anywhere;
        }
        .markdown-outline nav { padding: .25rem .4rem .5rem; }
        .markdown-outline a {
          display: block;
          overflow-wrap: anywhere;
          padding-block: .125rem;
          padding-inline: calc(.25rem + var(--depth) * .55rem) .25rem;
          border-radius: 4px;
          text-decoration: none;
        }
        .markdown-outline a:hover, .markdown-outline a:focus-visible { background: var(--code); }
        @media (min-width: 720px) {
          :root { --outline-width: clamp(12rem, 24vw, 20rem); }
          .markdown-outline { inset-block-start: 20px; inset-inline-end: 20px; max-height: calc(100% - 40px); }
          .markdown-outline[open] { width: var(--outline-width); }
          .markdown-outline[open] summary { border-bottom: 1px solid var(--line); }
          body.with-markdown-outline main { margin-inline-end: calc(var(--outline-width) + 12px); }
        }
        """

    // 应用在隔离域中读取已渲染的标题，目录文字和定位目标均取自当前正文。
    static let source = """
        (() => {
            const outline = document.querySelector('.markdown-outline');
            const content = document.querySelector('main');
            const navigation = outline.querySelector('nav');
            const summary = outline.querySelector('summary');
            const wide = matchMedia('(min-width: 720px)');

            // 业务作用：宽预览把目录放在独立右栏，窄预览把宽度留给正文。
            // 参数说明: 无。
            // 返回：根据目录的实际展开状态分配阅读宽度。
            function syncLayout() {
                document.body.classList.toggle('with-markdown-outline', wide.matches && outline.open && !outline.hidden);
            }

            // 业务作用：只索引此次发布页面的实际标题，按默认层级或手工声明排列。
            // 参数说明: 无。
            // 返回：替换已失效的目录条目，没有可用标题时收起入口。
            function refresh() {
                const headings = new Map();
                for (const heading of content.querySelectorAll('h1[id],h2[id],h3[id],h4[id],h5[id],h6[id]')) {
                    const label = heading.textContent.trim().replace(/\\s+/g, ' ');
                    if (label) {
                        headings.set(heading.id, { label, level: Number(heading.tagName[1]) });
                    }
                }
                const declaration = content.querySelector('template.markdown-outline-targets');
                const requested = new Set(
                    Array.from(declaration?.content.children ?? [], entry => entry.dataset.target).filter(id => headings.has(id))
                );
                const ids = requested.size ? requested : Array.from(headings.keys());
                const fragment = document.createDocumentFragment();
                let topLevel = 6;
                for (const id of ids) {
                    topLevel = Math.min(topLevel, headings.get(id).level);
                }
                for (const id of ids) {
                    const { label, level } = headings.get(id);
                    const link = document.createElement('a');
                    link.setAttribute('href', '#' + id);
                    link.dataset.heading = id;
                    link.style.setProperty('--depth', String(level - topLevel));
                    link.textContent = label;
                    fragment.append(link);
                }
                const hadFocus = navigation.contains(document.activeElement);
                const hadHeadings = !outline.hidden;
                outline.hidden = !fragment.childElementCount;
                if (!hadHeadings && !outline.hidden) {
                    outline.open = wide.matches;
                }
                navigation.replaceChildren(fragment);
                if (hadFocus && !outline.hidden) {
                    summary.focus({ preventScroll: true });
                }
                syncLayout();
            }

            navigation.addEventListener('click', event => {
                const link = event.target.closest('a[data-heading]');
                const heading = link && document.getElementById(link.dataset.heading);
                if (!heading || !content.contains(heading)) {
                    return;
                }
                event.preventDefault();
                if (!wide.matches) {
                    outline.open = false;
                    summary.focus({ preventScroll: true });
                }
                const padding = wide.matches ? 0 : summary.getBoundingClientRect().bottom + 6;
                if (globalThis.nateMarkdown) {
                    globalThis.nateMarkdown.goToHeading(heading, padding);
                } else {
                    window.scrollTo(0, window.scrollY + heading.getBoundingClientRect().top - padding);
                }
            });
            outline.addEventListener('toggle', syncLayout);
            wide.addEventListener('change', () => {
                outline.open = wide.matches && !outline.hidden;
                syncLayout();
            });
            globalThis.nateMarkdownOutline = { refresh };
            refresh();
        })();
        """
}
