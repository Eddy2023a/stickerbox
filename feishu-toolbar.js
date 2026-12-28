function StickerBoxEmojiToolbar(props) {
    const React = a(135896);
    return React.createElement(
        "span",
        {style: {display: "inline-flex", alignItems: "center"}},
        React.createElement(l.A, props),
        React.createElement("button", {
            className: "local-stickerbox-shortcut",
            type: "button",
            onClick: () => {
                fetch("http://127.0.0.1:47231/open/__STICKERBOX_SHORTCUT_KEY__", {
                    method: "POST", mode: "no-cors", credentials: "omit"
                }).catch(() => {
                    window.alert("表情匣未响应，请先从菜单栏打开表情匣。");
                });
            },
            title: "表情匣",
            "aria-label": "打开表情匣",
            onPointerDown: event => event.preventDefault(),
            style: {
                display: "inline-grid", placeItems: "center", flex: "none",
                width: 30, height: 30, borderRadius: 8,
                background: "var(--fill-tag,#e8f0ff)", border: 0, padding: 0, cursor: "pointer"
            },
            children: React.createElement("span", {
                "aria-hidden": true,
                style: {
                    position: "relative", display: "block", boxSizing: "border-box",
                    width: 20, height: 20, border: "1.8px solid currentColor", borderRadius: "50%",
                    color: "var(--primary-content-default,#3370ff)"
                },
                children: [
                    React.createElement("span", {
                        key: "eyes",
                        style: {
                            position: "absolute", width: 2.5, height: 2.5, top: 4, left: 3.5,
                            background: "currentColor", borderRadius: "50%", boxShadow: "6.5px 0 currentColor"
                        }
                    }),
                    React.createElement("span", {
                        key: "smile",
                        style: {
                            position: "absolute", width: 8, height: 4, left: 4.3, top: 8,
                            border: "1.5px solid currentColor", borderTop: 0, borderRadius: "0 0 7px 7px"
                        }
                    })
                ]
            })
        })
    );
}
