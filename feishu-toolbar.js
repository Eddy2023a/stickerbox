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

function focusStickerBoxComposer(container, focusAtEnd) {
    if (!container?.isConnected) return;
    const active = container.ownerDocument.activeElement;
    const editorHasFocus = active && container.contains(active)
        && (active.isContentEditable || active.matches("textarea"));
    if (!editorHasFocus) focusAtEnd?.();
}

function StickerBoxFormatToolbar({showNativeFormat, stickerBoxEditor, stickerBoxFocus, ...props}) {
    const React = a(135896);
    return React.createElement(
        "span",
        {style: {display: "inline-flex", alignItems: "center"}},
        React.createElement("style", null, stickerBoxToolbarStyle),
        React.createElement("button", {
            className: "local-stickerbox-shortcut",
            type: "button",
            onClick: () => {
                focusStickerBoxComposer(stickerBoxEditor?.current, stickerBoxFocus);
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
        showNativeFormat: c.t.use(context.state, context.props),
        stickerBoxEditor: context.editorContainerRef,
        stickerBoxFocus: context.editorFunctionMap.focusAtEnd
    })
};
