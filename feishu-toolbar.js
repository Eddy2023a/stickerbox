const stickerBoxToolbarStyle = `
.local-stickerbox-shortcut {
    appearance: none;
    display: inline-grid;
    place-items: center;
    flex: none;
    width: 32px;
    height: 30px;
    border: 0;
    border-radius: 8px;
    padding: 0;
    background: transparent;
    cursor: pointer;
}
.local-stickerbox-shortcut:hover {
    background: var(--fill-hover, rgba(103, 151, 255, .16));
}
.local-stickerbox-shortcut:focus-visible {
    outline: 2px solid var(--primary-content-default, #3370ff);
    outline-offset: 1px;
}
.local-stickerbox-face {
    position: relative;
    display: block;
    box-sizing: border-box;
    width: 25px;
    height: 25px;
    border: 1px solid rgba(255, 255, 255, .25);
    border-radius: 9px;
    background: linear-gradient(155deg, #3989ff, #3058e8);
    box-shadow: 0 1px 3px rgba(28, 71, 172, .32), inset 0 1px 1px rgba(255, 255, 255, .2);
    color: #fff;
}
.local-stickerbox-face::before {
    content: "";
    position: absolute;
    top: 6px;
    left: 5px;
    width: 3px;
    height: 3px;
    border-radius: 50%;
    background: currentColor;
    box-shadow: 10px 0 currentColor;
}
.local-stickerbox-face::after {
    content: "";
    position: absolute;
    top: 11px;
    left: 6px;
    width: 11px;
    height: 5px;
    border: 2px solid currentColor;
    border-top: 0;
    border-radius: 0 0 9px 9px;
    box-sizing: border-box;
}
.local-stickerbox-shortcut:hover .local-stickerbox-face {
    filter: brightness(1.1);
    transform: translateY(-1px);
}
.local-stickerbox-shortcut:active .local-stickerbox-face {
    transform: scale(.92);
}
@media (prefers-reduced-motion: no-preference) {
    .local-stickerbox-face {
        transition: transform 120ms ease, filter 120ms ease;
    }
}
`;

function focusStickerBoxComposer(button) {
    const editable = 'textarea:not([readonly]), [contenteditable="true"], [contenteditable="plaintext-only"]';
    const buttonBounds = button.getBoundingClientRect();
    const document = button.ownerDocument;

    for (let area = button.parentElement; area && area !== document.body; area = area.parentElement) {
        const candidates = Array.from(area.querySelectorAll(editable)).filter(element => {
            if (element.closest('[aria-hidden="true"], [inert]')) return false;
            const bounds = element.getBoundingClientRect();
            return bounds.width >= 150 && bounds.height > 0
                && bounds.bottom >= buttonBounds.top - 100
                && bounds.top <= buttonBounds.bottom + 12
                && bounds.right >= buttonBounds.left - 300
                && bounds.left <= buttonBounds.right;
        });
        if (candidates.length === 0) continue;

        const active = document.activeElement;
        if (candidates.some(element => element === active || element.contains(active))) return;

        // Nested editable nodes may belong to one composer. Never choose between separate editors.
        const editors = candidates.filter(element =>
            !candidates.some(other => other !== element && other.contains(element))
        );
        if (editors.length === 1) editors[0].focus({preventScroll: true});
        return;
    }
}

function StickerBoxFormatToolbar({showNativeFormat, ...props}) {
    const React = a(135896);
    return React.createElement(
        "span",
        {style: {display: "inline-flex", alignItems: "center"}},
        React.createElement("style", null, stickerBoxToolbarStyle),
        React.createElement("button", {
            className: "local-stickerbox-shortcut",
            type: "button",
            onClick: event => {
                focusStickerBoxComposer(event.currentTarget);
                // Let Feishu expose the focused editor to macOS before opening the panel.
                requestAnimationFrame(() => {
                    fetch("http://127.0.0.1:47231/open/__STICKERBOX_SHORTCUT_KEY__", {
                        method: "POST", mode: "no-cors", credentials: "omit"
                    }).catch(() => {
                        window.alert("表情匣未响应，请先从菜单栏打开表情匣。");
                    });
                });
            },
            title: "表情匣",
            "aria-label": "打开表情匣",
            onPointerDown: event => event.preventDefault(),
            children: React.createElement("span", {className: "local-stickerbox-face", "aria-hidden": true})
        }),
        showNativeFormat ? React.createElement(c.t.toolbar, props) : null
    );
}

const stickerBoxFormatModule = {
    ...c.t,
    use: (state, props) => c.t.use(state, props) || d.use(state, props),
    toolbar: StickerBoxFormatToolbar,
    generateParams: context => ({
        ...c.t.generateParams(context),
        showNativeFormat: c.t.use(context.state, context.props)
    })
};
