"""Rendering: the routes, the two fragments and the document.

ONE renderer serves both answers: `render_board` is what the document holds
at first paint and, verbatim, what an open tab is sent after a post, since
the host asks `page` for the fragment again. Datastar morphs a patch into
the element whose id it carries, so the fragment's own id is the whole of
the targeting.

The form is in the document, outside the board: a patch replaces the board
in every tab, and a visitor halfway through a message keeps it.
"""

from m0_http import LIVE_INIT, Datastar, Fragment, PageShell, attr, el, flag, text, void

# Pinned: a floating version lets an upstream release break this app
# without a commit here.
comptime DATASTAR_CDN = "https://cdn.jsdelivr.net/gh/starfederation/datastar@v1.0.4/bundles/datastar.js"

# The routes, written once: given to the table in `views.mojo` and used
# below, so a misspelled route is a compile error.
comptime PAGE = "/"
comptime MESSAGES = "/messages"
comptime HEALTH = "/health"

comptime BOARD_ID = "board"
comptime COMPOSE_ID = "compose"

comptime Frag = Fragment[Datastar]

comptime _STYLE = """<style>
body{font-family:system-ui,sans-serif;max-width:36rem;margin:2rem auto;padding:0 1rem}
form{display:flex;gap:.5rem;margin-bottom:1rem}
input{font:inherit;padding:.4rem;flex:1}
ul{list-style:none;padding:0}
li{padding:.4rem 0;border-bottom:1px solid #eee;white-space:pre-wrap}
.meta{color:#666;font-size:.85rem}
</style>"""


def render_board(messages: List[String]) raises -> String:
    """The `board` fragment: the messages, newest first, each escaped."""
    var f = Frag(BOARD_ID)
    if len(messages) == 0:
        f.raw(el("p", attr("class", "meta"), text("nothing yet")))
        return f^.finish()
    var rows = String()
    for i in range(len(messages) - 1, -1, -1):
        rows += el("li", "", text(messages[i]))
    f.raw(el("ul", "", rows))
    return f^.finish()


def render_compose() raises -> String:
    """The `compose` fragment: the form.

    `f.el` writes the submit action,
    `data-on:submit__prevent="@post('/messages', {contentType: 'form'})"`,
    which posts the form's fields urlencoded and no signals. `data-bind:text`
    ties the field to `$text`, which `post`'s answer empties. An `<input>`
    is a void element: `void` writes it, where `el` would close it.
    """
    var f = Frag(COMPOSE_ID)
    f.raw(f.el("form", "post", MESSAGES, "",
        void("input",
            attr("name", "text") + flag("data-bind:text") + flag("required")
            + attr("maxlength", "500") + attr("autocomplete", "off")
            + attr("placeholder", "say something"),
        ),
        el("button", "", "Post"),
    ))
    return f^.finish()


struct Site(PageShell):
    """The document around the board: the head, the form, and the
    `data-init` that keeps the page live. `wrap` runs only when a whole
    document was asked for, never for the fragment an open tab is sent."""

    def __init__(out self):
        pass

    def wrap(self, fragment: String) raises -> String:
        # `LIVE_INIT` asks for this page's own address again, as a stream,
        # and opens it again whenever it ends, a restart included.
        return String(
            '<!doctype html>\n<html lang="en">\n<head>\n<meta charset="utf-8">\n'
            '<meta name="viewport" content="width=device-width,initial-scale=1">\n',
            el("title", "", text("__M0_APP__")),
            '\n<script type="module" src="', DATASTAR_CDN, '"></script>\n',
            _STYLE,
            "\n</head>\n<body",
            attr("data-init", LIVE_INIT),
            ">\n<main>\n",
            el("h1", "", text("__M0_APP__")),
            "\n",
            render_compose(),
            "\n",
            fragment,
            "\n</main>\n</body>\n</html>\n",
        )
