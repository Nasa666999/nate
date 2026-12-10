import WebKit

@MainActor
enum MarkdownReadingScript {
    static let world = WKContentWorld.world(name: "NateMarkdown")
    static let channel = "markdownReading"

    /// 业务作用：同窗和快照共用离线网页配置，为已渲染的标题提供目录和页内定位。
    /// 参数说明: 无。
    /// 返回：禁用正文脚本和持久存储的配置，缺少标题时保留当前阅读位置。
    static func configuration() -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.websiteDataStore = .nonPersistent()
        // WebKit 会把缺少目标的 #top 当作页首。保留有效链接的原生导航，只拦截无目标的激活。
        let navigation = """
            document.addEventListener('click', event => {
                const link = event.target.closest('a[href^="#"]');
                if (link && !document.getElementById(link.getAttribute('href').slice(1))) {
                    event.preventDefault();
                }
            });
            """
        configuration.userContentController.addUserScript(
            WKUserScript(
                source: navigation,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true,
                in: world
            )
        )
        configuration.userContentController.addUserScript(
            WKUserScript(
                source: MarkdownOutlineReading.source,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true,
                in: world
            )
        )
        return configuration
    }

    // 只在应用的隔离执行域关联源段落。文档文字和外部图片没有执行脚本或调用原生入口的资格。
    static let source = """
        (() => {
            const content = document.querySelector('main');
            let blocks = [];
            let generation = '';
            let expectedScroll = null;
            let queued = false;
            let imageRequest = null;
            let imageActionsAllowed = false;
            let nextImage = 0;
            let remoteBytes = 0;
            // 业务作用：向原生阅读区转交必须复验页面身份的事件。
            // 参数说明:
            // - message: 隔离域构造的页面动作。
            // 返回：将事件排队交给原生消息入口。
            function send(message) {
                window.webkit.messageHandlers.markdownReading.postMessage(message);
            }

            // 业务作用：从应用生成的定位节点取得它对应的源码行。
            // 参数说明:
            // - node: 带有源码行号的块。
            // 返回：该块的零基行号。
            function lineOf(node) {
                return Number(node.dataset.line);
            }

            // 业务作用：在实际排版中定位正在阅读的段落，适应换行及图片高度变化。
            // 参数说明: 无。
            // 返回：位于视口顶部或其之前最近的源码块序号，空页没有有效序号。
            function topIndex() {
                let low = 0;
                let high = blocks.length;
                while (low < high) {
                    const middle = Math.floor((low + high) / 2);
                    if (blocks[middle].getBoundingClientRect().top <= 1) {
                        low = middle + 1;
                    } else {
                        high = middle;
                    }
                }
                return Math.max(0, low - 1);
            }

            // 业务作用：把实际阅读位置与屏幕当前显示的页面绑定。
            // 参数说明: 无。
            // 返回：页内源行及页面身份，空页或位于开头时无需映射。
            function readingAnchor() {
                const block = blocks[topIndex()];
                return block && window.scrollY > 1 ? { page: generation, line: lineOf(block) } : null;
            }

            // 业务作用：用有限的文字识别换页前后可能移动行号的阅读段落。
            // 参数说明:
            // - node: 原页面或新页面的源段落块。
            // 返回：标签和文字前缀组成的匹配线索。
            function blockKey(node) {
                const first = node.firstChild;
                const text = node.tagName === 'LI' && first?.nodeType === Node.TEXT_NODE
                    ? first.textContent : node.textContent;
                return node.tagName + ':' + text.trim().slice(0, 160);
            }

            // 业务作用：执行程序滚动并阻止回送，避免双向同步反复移动两侧。
            // 参数说明:
            // - y: 文档中的纵向目标坐标。
            // 返回：记录 WebKit 裁剪后的真实滚动位置。
            function scroll(y) {
                window.scrollTo(0, y);
                expectedScroll = window.scrollY;
            }

            // 业务作用：确定物理行的起点，避免行末链接抢占长行开头。
            // 参数说明:
            // - line: 要定位的零基源码行。
            // 返回：第一个源行号大于或等于目标的块序号，超过末行时为块数。
            function lowerBound(line) {
                let low = 0;
                let high = blocks.length;
                while (low < high) {
                    const middle = Math.floor((low + high) / 2);
                    if (lineOf(blocks[middle]) < line) {
                        low = middle + 1;
                    } else {
                        high = middle;
                    }
                }
                return low;
            }

            // 业务作用：从源码定位到一行的开头，空白源行沿用前一个显示块。
            // 参数说明:
            // - line: 要定位的零基源码行。
            // 返回：精确命中的首个片段或最近的可读块序号。
            function indexAtLine(line) {
                const index = lowerBound(line);
                return index < blocks.length && lineOf(blocks[index]) === line ? index : Math.max(0, index - 1);
            }

            // 业务作用：原地发布完整新正文，用同段内容及块内偏移保持阅读位置。
            // 参数说明:
            // - body: 应用已经转义和验证的正文。
            // - page: 本次完整渲染请求的页面身份。
            // - anchor: 能按修订映射的原页面及源行，新旧证据不匹配时为空。
            // 返回：换代并恢复可定位的阅读位置。
            function replace(body, page, anchor) {
                const oldIndex = topIndex();
                const old = blocks[oldIndex];
                const oldLine = old ? lineOf(old) : 0;
                const key = old ? blockKey(old) : null;
                const ordinal = old ? oldIndex - lowerBound(oldLine) : 0;
                const offset = old ? -old.getBoundingClientRect().top : 0;
                const wasAtStart = window.scrollY <= 1;
                // 查询锚点后仍可能有用户滚动，只有当前页和行仍一致才可沿用映射。
                const mapped = anchor?.page === generation && anchor.oldLine === oldLine ? anchor.newLine : null;
                generation = page;
                imageRequest = null;
                imageActionsAllowed = true;
                remoteBytes = 0;
                content.innerHTML = body;
                globalThis.nateMarkdownOutline.refresh();
                blocks = Array.from(content.querySelectorAll('[data-line]'));
                if (wasAtStart || !blocks.length) {
                    scroll(0);
                    return;
                }
                const targetLine = mapped ?? oldLine;
                const start = indexAtLine(targetLine);
                let selected = blocks[start];
                if (lineOf(selected) === targetLine) {
                    const end = lowerBound(targetLine + 1);
                    // 行号相同的多个 SPAN 可能相距数屏；先按原片段的次序和内容核对实际阅读点。
                    selected = blocks[Math.min(start + ordinal, end - 1)];
                    if (key && blockKey(selected) !== key) {
                        for (let i = start; i < end; i++) {
                            if (blockKey(blocks[i]) === key) {
                                selected = blocks[i];
                                break;
                            }
                        }
                    }
                }
                if (key && blockKey(selected) !== key &&
                    !(mapped !== null && lineOf(selected) === mapped && selected.tagName === old?.tagName)) {
                    let distance = Infinity;
                    for (const block of blocks) {
                        const delta = Math.abs(lineOf(block) - targetLine);
                        if (delta < distance && blockKey(block) === key) {
                            selected = block;
                            distance = delta;
                        }
                    }
                }
                const rect = selected.getBoundingClientRect();
                scroll(window.scrollY + rect.top + Math.max(0, Math.min(offset, rect.height - 1)));
            }

            // 业务作用：按同修订源码视口移动当前阅读区。
            // 参数说明:
            // - line: 当前原生编辑器的零基顶行。
            // - page: 原生同步动作对应的页面身份。
            // 返回：当前页定位到对应块，过期动作不会移动页面。
            function goToLine(line, page) {
                if (page !== generation) {
                    return;
                }
                const block = blocks[indexAtLine(line)];
                if (block) {
                    scroll(line === 0 ? 0 : window.scrollY + block.getBoundingClientRect().top);
                }
            }

            // 业务作用：目录跳转优先报告实际选中的标题，即使页尾高度限制了其屏幕位置。
            // 参数说明:
            // - heading: 当前页面中目录条目对应的实际标题。
            // - padding: 窄栏目录入口在阅读区顶部占用的高度。
            // 返回：定位本页标题，并让原生端按当前修订和同步设置决定是否移动源码。
            function goToHeading(heading, padding) {
                scroll(window.scrollY + heading.getBoundingClientRect().top - padding);
                send({ action: 'scroll', page: generation, line: lineOf(heading) });
            }

            // 仅可信点击能授权一次图片读取，节点和页面换代后迟到字节无权写入。
            content.addEventListener('click', event => {
                const button = event.target.closest('button[data-image]');
                if (!button || !event.isTrusted || !imageActionsAllowed || imageRequest) {
                    return;
                }
                if (remoteBytes >= 8388608) {
                    button.textContent = (button.dataset.alt || '图片') + ' · 已达到页面图片容量';
                    button.disabled = true;
                    return;
                }
                const id = ++nextImage;
                imageRequest = { id, button };
                button.disabled = true;
                button.textContent = (button.dataset.alt || '图片') + ' · 正在加载…';
                send({ action: 'image', page: generation, id, url: button.dataset.image });
            });

            // 业务作用：旧修订仍可阅读，但其按钮不再授权联网。
            // 参数说明:
            // - page: 需要撤销新请求的原页面。
            // 返回：旧页中止图片入口，正文与滚动保持可用。
            function pauseImageActions(page) {
                if (page !== generation) {
                    return;
                }
                imageActionsAllowed = false;
                for (const button of content.querySelectorAll('button[data-image]')) {
                    button.disabled = true;
                    button.textContent = (button.dataset.alt || '图片') + ' · 预览更新后可加载';
                }
            }

            // 业务作用：只有原页面和原按钮仍有效时显示用户授权读取的位图。
            // 参数说明:
            // - page: 请求对应的阅读页面。
            // - id: 该页对应的按钮请求身份。
            // - source: 已验证位图的数据地址，读取失败时为空。
            // - width: 已验证的图片宽度。
            // - height: 已验证的图片高度。
            // 返回：原位置显示图片或失败信息，过期结果不进入页面。
            function finishImage(page, id, source, width, height) {
                if (page !== generation || imageRequest?.id !== id) {
                    return;
                }
                const { button } = imageRequest;
                imageRequest = null;
                if (remoteBytes + source.length > 8388608) {
                    button.textContent = (button.dataset.alt || '图片') + ' · 已达到页面图片容量';
                    return;
                }
                if (!source) {
                    button.textContent = (button.dataset.alt || '图片') + ' · 加载失败，点击重试';
                    button.disabled = false;
                    return;
                }
                remoteBytes += source.length;
                const image = document.createElement('img');
                image.alt = button.dataset.alt;
                image.width = width;
                image.height = height;
                image.src = source;
                const slot = button.dataset.imageSlot;
                const placeholder = slot && content.querySelector('[data-image-placeholder="' + slot + '"]');
                if (placeholder) {
                    // 加载时只替换本页该链接中的占位，点击权限已由外部按钮单独取得。
                    placeholder.replaceWith(image);
                    button.remove();
                } else {
                    button.replaceWith(image);
                }
            }

            window.addEventListener('scroll', () => {
                if (queued) {
                    return;
                }
                queued = true;
                requestAnimationFrame(() => {
                    queued = false;
                    if (expectedScroll !== null && Math.abs(window.scrollY - expectedScroll) < 1) {
                        expectedScroll = null;
                        return;
                    }
                    expectedScroll = null;
                    const block = blocks[topIndex()];
                    if (block) {
                        send({ action: 'scroll', page: generation, line: lineOf(block) });
                    }
                });
            }, { passive: true });
            globalThis.nateMarkdown = { replace, readingAnchor, goToLine, goToHeading, pauseImageActions, finishImage };
            send({ action: 'ready' });
        })();
        """
}
